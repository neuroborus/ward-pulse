import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart'
    show normalizeGeminiApiPlatformReportJson;
import 'package:ward_pulse_phone/dashboard/connection_snapshot_cache.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/providers/provider_credential_store.dart';
import 'package:ward_pulse_phone/providers/scoped_reporting_credential.dart';
import 'package:ward_pulse_phone/providers/claude_account_store.dart';
import 'package:ward_pulse_phone/providers/codex_account_store.dart';
import 'package:ward_pulse_phone/providers/connection_rejection_notice.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/sync/claude_account_client.dart';
import 'package:ward_pulse_phone/sync/codex_account_client.dart';
import 'package:ward_pulse_phone/sync/openai_reporting_client.dart';
import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/apply_alert_settings.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_repository.dart';
import 'package:ward_pulse_phone/dashboard/plan_recoveries.dart';
import 'package:ward_pulse_phone/settings/alert_threshold_preferences.dart';
import 'package:ward_pulse_phone/settings/recovery_notification_preferences.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/headless_provider_sync.dart';
import 'package:ward_pulse_phone/sync/data_mode.dart';
import 'package:ward_pulse_phone/sync/provider_sync_once.dart' as worker;
import 'package:ward_pulse_phone/sync/provider_sync_once.dart'
    hide providerSyncOnce;
import 'package:ward_pulse_phone/sync/manual_refresh_window.dart';
import 'package:ward_pulse_phone/sync/watch_sync_service.dart';
import 'package:ward_pulse_phone/sync/automatic_poll.dart';
import 'package:ward_pulse_phone/sync/recovery_notifications.dart';
import 'package:ward_pulse_phone/sync/recovery_wake.dart';
import 'package:ward_pulse_phone/sync/recovery_watchlist.dart';
import 'package:ward_pulse_phone/widget/phone_widget_preferences.dart';
import 'package:ward_pulse_phone/widget/phone_widget_sync.dart';

import 'budget_declarations_test_support.dart';
import 'connection_cache_test_support.dart';
import 'cursor_billing_test_support.dart';
import 'selected_data_freshness_test_support.dart';

void main() {
  setUp(injectBudgetDeclarations);
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test(
    'setup failure after wholly skipped work cannot mark the widget stale',
    () async {
      var staleWrites = 0;
      await providerSyncOnce(
        load: (_) async {
          final poll = AutomaticPollContext.current!;
          poll.skipped['openai.platform'] = AutomaticPollSkipped(
            'openai.platform',
            CredentialVersion({}),
            DateTime.utc(2026, 11, 6),
          );
          throw StateError('Synthetic post-load failure');
        },
        markWidgetStale: ({required isCurrent}) async {
          staleWrites++;
        },
        logFailure: (_, _, _) {},
      );
      expect(staleWrites, 0);
    },
  );
  test(
    'setup failure marks only the rows claimed before setup began',
    () async {
      final calls = _bindSurfaces(
        replies: {
          'beginLoad': {
            'load': 2,
            'settingsRevision': 0,
            'observed': 4,
            'established': true,
          },
        },
      );
      final observed = <int?>[];
      await providerSyncOnce(
        load: (_) async => throw StateError('Synthetic setup failure'),
        markWidgetStale: ({required isCurrent}) async {
          observed.add(PhoneWidgetPublicationInput.current?.observed);
        },
        logFailure: (_, _, _) {},
      );
      expect(calls, ['beginLoad']);
      expect(observed, [4]);
    },
  );
  test(
    'both registered headless tasks retain their automatic origin',
    () async {
      for (final entry
          in {
            HeadlessProviderSync.taskName: AutomaticPollOrigin.periodic,
            WorkmanagerRecoveryWakeScheduler.taskName:
                AutomaticPollOrigin.resetWake,
          }.entries) {
        AutomaticPollOrigin? observed;
        await runHeadlessProviderTask(
          entry.key,
          sync: () async {
            observed = AutomaticPollContext.current?.origin;
          },
        );
        expect(observed, entry.value);
        expect(AutomaticPollContext.current, isNull);
      }
    },
  );

  group('production shared collection rejection wiring', () {
    late NativeCacheTestBridge bridge;
    setUpAll(AndroidFlutterLocalNotificationsPlugin.registerWith);
    setUpAll(() async {
      bridge = await NativeCacheTestBridge.start();
    });
    tearDownAll(() => bridge.close());
    setUp(() async {
      FlutterSecureStorage.setMockInitialValues({});
      await bridge.reset();
      await bridge.invoke('mode-authority', 'initializeMode', {});
    });
    test(
      'periodic headless sync reads the saved Gemini report without HTTP',
      () async {
        const source = ProviderConnectionId.googleGeminiApiPlatform;
        final secure = FakeSecureStorage();
        final platform = ObservingCachePlatform(bridge.platform('headless'));
        final credentials = SecureProviderCredentialStore(
          storage: secure,
          platform: platform,
        );
        await credentials.writeSecret(
          source,
          jsonEncode({
            'accountId': 'gemini-fixture@example.invalid',
            'projectId': 'project-example',
            'subject': 'synthetic-google-subject',
          }),
        );
        final version = (await credentials.readVersion(source))!;
        final cache = ConnectionSnapshotCache(
          connection: source.storageKey,
          platform: platform,
          readCredentialVersion: () => credentials.readVersion(source),
        );
        final retrievedAt = DateTime.utc(2024, 3, 1, 0, 4);
        const fixtures = '../../fixtures/providers/google';
        final seeded = DashboardSnapshot.fromJsonString(
          normalizeGeminiApiPlatformReportJson(
            jsonEncode({
              'accountId': 'google-project-local',
              'projectId': 'project-example',
              'requestedAtMicros': retrievedAt.microsecondsSinceEpoch,
              'retrievedAtMicros': retrievedAt.microsecondsSinceEpoch,
              'pages': [
                {
                  'responseJson':
                      File(
                        '$fixtures/gemini_monitoring_page_1.json',
                      ).readAsStringSync(),
                },
                {
                  'pageToken': 'synthetic-page-2',
                  'responseJson':
                      File(
                        '$fixtures/gemini_monitoring_page_2.json',
                      ).readAsStringSync(),
                },
              ],
            }),
          ),
        );
        expect(await cache.store(seeded, version), isTrue);

        final sourceCalls = <String>[];
        String? selectedCache;
        platform.beforeInvoke = (method, arguments) {
          if (arguments['connection'] == source.storageKey) {
            sourceCalls.add(method);
          }
        };
        platform.onComplete = (method, arguments, result) {
          if (method == 'readSnapshot' &&
              arguments['connection'] == source.storageKey &&
              result is Map &&
              result['valid'] == true) {
            selectedCache = result['snapshot'] as String? ?? selectedCache;
          }
        };
        final requests = <Uri>[];
        var clients = 0;
        final output = _SurfaceCapture();
        _bindSurfaces(
          capture: output,
          replies: {'watchSummaryEstablished': false},
        );
        final succeeded = await HttpOverrides.runZoned(
          () => runHeadlessProviderTask(
            HeadlessProviderSync.taskName,
            sync:
                () => providerSyncOnce(
                  load:
                      (owner) => loadProviderSyncWork(
                        owner,
                        createLive:
                            () => PhoneLiveBindings.create(
                              secureStorage: secure,
                              cachePlatform: platform,
                            ),
                        readWindows: (_) => const [],
                      ),
                ),
          ),
          createHttpClient: (_) {
            clients++;
            return _RecordingOfflineClient(requests);
          },
        );

        expect(succeeded, isTrue);
        expect(clients, greaterThan(0));
        expect(sourceCalls, contains('readSnapshot'));
        expect(sourceCalls, isNot(contains('acquireFetch')));
        expect(sourceCalls, isNot(contains('writeSnapshot')));
        expect(requests, isEmpty);
        final report = DashboardSnapshot.fromJsonString(
          selectedCache!,
        ).accounts.singleWhere((account) => account.source == source);
        expect(report.lastSuccessfulSyncAt, retrievedAt);
        expect(report.buckets.first.requests, 11);
        final proof = output.watchSelections.single!;
        expect(
          proof['versions'],
          containsPair(source.storageKey, version.values),
        );
        expect(proof['payloadOrders'], contains(source.storageKey));
      },
    );
    for (final boundary in [
      'cache capture',
      'paired cache read',
      'rejected cache pair',
      'cache pair during reconnect',
      'credential read after a valid cache pair',
      'cache probe before activation',
      'fetch acquisition',
      'credential read and rejected final lease',
      'credential read and throwing final lease check',
    ]) {
      final reconnectDuringPair = boundary == 'cache pair during reconnect';
      final reconnectAfterPair =
          boundary == 'credential read after a valid cache pair';
      final activatesAfterProbe = boundary == 'cache probe before activation';
      final pendingReconnect = reconnectDuringPair || reconnectAfterPair;
      final rejectedPair =
          boundary == 'rejected cache pair' || reconnectDuringPair;
      final acquisitionFails = boundary == 'fetch acquisition';
      final finalLeaseRejects =
          boundary == 'credential read and rejected final lease';
      final finalLeaseThrows =
          boundary == 'credential read and throwing final lease check';
      final finalLeaseFails = finalLeaseRejects || finalLeaseThrows;
      final pairedReadFails =
          boundary == 'paired cache read' || acquisitionFails;
      final readThrows = !pendingReconnect && !acquisitionFails;
      test('unavailable initial $boundary preserves newer surfaces', () async {
        const id = ProviderConnections.cursorPlan;
        final secure = FakeSecureStorage();
        final foreground = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await foreground.writeSecret(id, 'synthetic-session');
        final version = (await foreground.readVersion(id))!;
        if (activatesAfterProbe) await foreground.deleteSecret(id);
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
        );
        await SecurePhoneWidgetPreferenceStore().write(
          const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
        );

        final reading = Completer<void>();
        final release = Completer<void>();
        final older = ObservingCachePlatform(bridge.platform('older'));
        var credentialReads = 0;
        var failedSecureReads = 0;
        var failedPairs = 0;
        Object? pairReply;
        Object? finalLeaseReply;
        Object? credentialMode;
        Object? initialMode;
        CredentialVersion? reconnect;
        if (finalLeaseFails) {
          secure.onRead = (key, _) {
            if (key == secure.failReadKey) failedSecureReads++;
          };
        }
        older.onComplete = (method, arguments, result) async {
          if (arguments['connection'] != id.storageKey) return;
          if (method == 'readSnapshot' && arguments['forSelection'] != true) {
            pairReply = result;
            if (reconnectAfterPair)
              reconnect = await foreground.beginReconnect(id);
            if (finalLeaseFails) secure.failReadKey = secure.values.keys.single;
          }
          if (finalLeaseFails && _isFinalFetchCheck(method, arguments)) {
            finalLeaseReply = result;
            secure.failReadKey = null;
            if (finalLeaseThrows) {
              throw StateError('Synthetic final fetch validation failure.');
            }
          }
          if (pendingReconnect &&
              method == 'acquire' &&
              arguments['action'] == 'read') {
            credentialMode = (result as Map)['mode'];
          }
          if (activatesAfterProbe &&
              credentialReads == 1 &&
              method == 'finish' &&
              arguments['operation'] == 'release') {
            initialMode = (result as Map)['mode'];
            await foreground.writeSecret(id, 'synthetic-reconnect');
          }
          if ((pendingReconnect || activatesAfterProbe || finalLeaseFails) &&
              method == 'releaseFetch') {
            reading.complete();
            await release.future;
          }
        };
        older.beforeInvoke = (method, arguments) async {
          if (arguments['connection'] != id.storageKey) return;
          if (finalLeaseRejects && _isFinalFetchCheck(method, arguments)) {
            // Retire only this fetch; the final check sees the native rejection.
            await bridge.invoke('older', 'releaseFetch', arguments);
          }
          if (rejectedPair && method == 'readSnapshot') {
            await foreground.deleteSecret(id);
            if (reconnectDuringPair)
              reconnect = await foreground.beginReconnect(id);
          }
          if (pairedReadFails && method == 'readSnapshot') {
            failedPairs++;
            throw StateError('Synthetic paired cache read failure.');
          }
          if ((pairedReadFails || (rejectedPair && !pendingReconnect)) &&
              method == 'acquireFetch') {
            reading.complete();
            await release.future;
            if (acquisitionFails) {
              throw StateError('Synthetic fetch acquisition failure.');
            }
          }
          if (method != 'acquire' || arguments['action'] != 'read') return;
          credentialReads++;
          if (finalLeaseFails) return;
          if (activatesAfterProbe) {
            if (credentialReads == 2) {
              throw StateError('Synthetic credential read failure.');
            }
            return;
          }
          if (rejectedPair || pendingReconnect) {
            if (!pendingReconnect && credentialReads > 2) {
              throw StateError('Synthetic credential read failure.');
            }
            return;
          }
          if (!pairedReadFails) {
            reading.complete();
            await release.future;
          }
          if (!pairedReadFails || credentialReads > 1) {
            throw StateError('Synthetic credential read failure.');
          }
        };
        final capture = _SurfaceCapture();
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        PhoneLiveBindings createLive(
          ConnectionCachePlatform platform,
          _CursorPlanTransport transport,
        ) => PhoneLiveBindings.create(
          secureStorage: secure,
          cachePlatform: platform,
          cursorClient: CursorPlanClient(
            http: ProviderReportingHttp(transport: transport),
          ),
        );
        Future<void> run(PhoneLiveBindings live) => providerSyncOnce(
          load:
              (owner) => loadProviderSyncWork(
                owner,
                createLive: () => live,
                readWindows: (_) => const [],
              ),
          logFailure: (step, error, _) => failures.add((step, error)),
        );

        if (reconnectAfterPair) {
          await createLive(
            bridge.platform('seed'),
            const _CursorPlanTransport(40),
          ).repository.load();
        }
        var requests = 0;
        final olderLive = createLive(
          older,
          _CursorPlanTransport(40, onRequest: () => requests++),
        );
        final pending = run(olderLive);
        try {
          await Future.any([
            reading.future,
            pending.then<void>((_) {
              throw StateError('Headless load finished before the barrier.');
            }),
          ]);
          if (reconnectAfterPair) {
            expect(pairReply, containsPair('valid', true));
            expect(pairReply, containsPair('rowId', isA<String>()));
          }
          if (finalLeaseFails) {
            expect(pairReply, containsPair('valid', true));
            expect(failedSecureReads, 1);
            expect(finalLeaseReply, finalLeaseThrows);
          }
          if (rejectedPair) expect(pairReply, containsPair('valid', false));
          if (activatesAfterProbe) {
            expect(initialMode, 'deleted');
            expect(pairReply, isNull);
          }
          if (rejectedPair || pendingReconnect) {
            expect(await foreground.readVersion(id), isNull);
            if (pendingReconnect) {
              expect(credentialMode, 'pending');
              expect(
                await foreground.completeReconnect(
                  id,
                  'synthetic-reconnect',
                  reconnect!,
                ),
                isTrue,
              );
            } else {
              await foreground.writeSecret(id, 'synthetic-reconnect');
            }
          }
          final publishedVersion = (await foreground.readVersion(id))!;
          expect(
            publishedVersion.sameCache(version),
            !(rejectedPair || pendingReconnect || activatesAfterProbe),
          );
          final newerLive = createLive(
            bridge.platform('newer'),
            const _CursorPlanTransport(70),
          );
          await run(newerLive);
          expect(failures, isEmpty);
          expect(_watchUsage(capture.watchSummaries.single), {
            cursorOwnPoolId: 70,
          });
          expect(capture.widgetData['row_0_percent'], '30% left');
          expect(capture.widgetData['stale'], '0');
          final foregroundSnapshot =
              reconnectAfterPair || finalLeaseFails
                  ? await newerLive.repository.load()
                  : null;
          final published = Map.of(capture.widgetData);
          final dispatched = List.of(calls);
          // The older run resumes against the newer saved choices and
          // notification bookkeeping, with Android notifications enabled.
          const storage = FlutterSecureStorage();
          // The test platform returns its live backing map; keep a copy.
          final savedState =
              finalLeaseFails ? Map.of(await storage.readAll()) : null;
          final posted = <MethodCall>[];
          if (finalLeaseFails) {
            const notifications = MethodChannel(
              'dexterous.com/flutter/local_notifications',
            );
            final messenger =
                TestDefaultBinaryMessengerBinding
                    .instance
                    .defaultBinaryMessenger;
            addTearDown(
              () => messenger.setMockMethodCallHandler(notifications, null),
            );
            messenger.setMockMethodCallHandler(notifications, (call) async {
              if (call.method == 'show') posted.add(call);
              return true;
            });
          }
          release.complete();
          await pending;

          expect(calls, dispatched);
          expect(capture.widgetData, published);
          if (finalLeaseFails) {
            expect(posted, isEmpty);
            expect(await storage.readAll(), savedState);
            expect(
              (await SecureWatchRingPreferenceStore().read()).selectedIds,
              [cursorOwnPoolId],
            );
            expect(
              (await SecurePhoneWidgetPreferenceStore().read()).selectedIds,
              [cursorOwnPoolId],
            );
          }
          expect(failedPairs, pairedReadFails ? 1 : 0);
          expect(
            credentialReads,
            rejectedPair
                ? 3
                : (reconnectAfterPair ||
                        activatesAfterProbe ||
                        finalLeaseFails ||
                        (pairedReadFails && !acquisitionFails)
                    ? 2
                    : 1),
          );
          expect(requests, 0);
          expect(
            (await foreground.readVersion(id))?.sameCache(publishedVersion),
            isTrue,
          );
          final (step, error) = failures.single;
          expect(step, 'setup');
          final failure = error as DashboardLoadException;
          if (readThrows) {
            expect(failure.issue, DashboardSyncIssue.credentialUnavailable);
            final outcome = failure.reportingOutcomes.single;
            expect(outcome.connection, id);
            expect(outcome.category, ReportingOutcomeCategory.localReadFailure);
            expect(outcome.source, ReportingOutcomeSource.local);
            expect(outcome.credentialVersion, isNull);
          } else {
            expect(failure.details, 'Connection changed during refresh.');
            expect(failure.reportingOutcomes, isEmpty);
          }
          expect(
            failure.snapshotOrdering[id.storageKey]?.selectionUnverified,
            isTrue,
          );
          expect(await olderLive.repository.isFailureCurrent(failure), isFalse);
          if (foregroundSnapshot != null) {
            expect(
              foregroundSnapshot.accounts.single.allowances
                  .singleWhere(
                    (allowance) => allowance.id == 'cursor-plan-models',
                  )
                  .usedPercent,
              70,
            );
            expect(
              await newerLive.repository.isSnapshotCurrent(foregroundSnapshot),
              isTrue,
            );
          }
        } finally {
          if (!release.isCompleted) release.complete();
          await pending;
        }
      });
    }
    test(
      'a valid empty cache pair cannot qualify a later Codex storage failure',
      () async {
        final secure = FakeSecureStorage();
        final platform = ObservingCachePlatform(bridge.platform('worker'));
        final key = ProviderConnections.codexPlan.storageKey;
        final now = DateTime.utc(2026, 11, 5);
        await SecureCodexAccountStore(
          storage: secure,
          platform: platform,
        ).write(
          CodexAccountSession(
            accessToken: 'synthetic-access',
            refreshToken: 'synthetic-refresh',
            accountId: 'synthetic-account',
            refreshedAt: now,
          ),
        );
        Object? cachePair;
        platform.onComplete = (method, arguments, result) {
          if (arguments['connection'] == key && method == 'readSnapshot') {
            cachePair = result;
          }
        };
        var codexReads = 0;
        platform.beforeInvoke = (method, arguments) {
          if (arguments['connection'] != key ||
              method != 'acquire' ||
              arguments['action'] != 'read') {
            return;
          }
          if (++codexReads == 2) {
            throw StateError('Synthetic Codex credential read failure.');
          }
        };
        var requests = 0;
        final live = PhoneLiveBindings.create(
          secureStorage: secure,
          cachePlatform: platform,
          codexClient: CodexAccountClient(
            transport: _RejectedCodexTransport(),
            clock: () => now,
          ),
          cursorClient: CursorPlanClient(
            http: ProviderReportingHttp(
              transport: _CursorPlanTransport(70, onRequest: () => requests++),
            ),
          ),
        );
        await live.credentialStore.writeSecret(
          ProviderConnections.cursorPlan,
          'synthetic-session',
        );
        final calls = _bindSurfaces();
        final failures = <(String, Object)>[];
        await providerSyncOnce(
          load:
              (owner) => loadProviderSyncWork(
                owner,
                createLive: () => live,
                readWindows: (_) => const [],
              ),
          logFailure: (step, error, _) => failures.add((step, error)),
        );

        expect(cachePair, containsPair('valid', true));
        expect(cachePair, containsPair('order', isA<String>()));
        expect((cachePair as Map)['snapshot'], isNull);
        expect(codexReads, 2);
        expect(requests, 1);
        expect(calls, isEmpty);
        final (step, error) = failures.single;
        expect(step, 'setup');
        final failure = error as DashboardLoadException;
        expect(failure.issue, DashboardSyncIssue.codexUnavailable);
        expect(failure.snapshotOrdering[key]?.selectionUnverified, isTrue);
        expect(await live.repository.isFailureCurrent(failure), isFalse);
      },
    );
    for (final providerFails in [false, true]) {
      final scenario =
          providerFails ? 'current provider failure' : 'unverified selection';
      test('headless widget stale handling after $scenario', () async {
        const id = ProviderConnections.openAiPlatform;
        final secure = FakeSecureStorage();
        final foreground = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await foreground.writeSecret(id, 'synthetic-reporting-key');
        final version = (await foreground.readVersion(id))!;
        final platform = ObservingCachePlatform(bridge.platform('headless'));
        var selectionReads = 0;
        var stored = false;
        platform.beforeInvoke = (method, arguments) {
          if (method != 'readSnapshot' ||
              arguments['connection'] != id.storageKey ||
              arguments['forSelection'] != true) {
            return;
          }
          selectionReads++;
          // The first read selects the fetched report. Fail the final paired
          // reread after the aggregate's fallback has completed.
          if (!providerFails && selectionReads == 2) {
            throw StateError('Synthetic final paired read failure.');
          }
        };
        platform.onComplete = (method, arguments, result) {
          if (method == 'writeSnapshot' &&
              arguments['connection'] == id.storageKey &&
              result is Map) {
            stored = result['status'] == 'stored';
          }
        };
        final capture = _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        final live = PhoneLiveBindings.create(
          secureStorage: secure,
          cachePlatform: platform,
          openAiClient: OpenAiReportingClient(
            http: ProviderReportingHttp(
              transport: _OpenAiReportingTransport(
                providerFails: providerFails,
              ),
            ),
          ),
        );
        await providerSyncOnce(
          load: (owner) => loadProviderSyncWork(owner, createLive: () => live),
          logFailure: (step, error, _) => failures.add((step, error)),
        );

        expect((await foreground.readVersion(id))?.sameCache(version), isTrue);
        expect(selectionReads, providerFails ? 1 : 2);
        expect(stored, !providerFails);
        final (step, error) = failures.single;
        expect(step, 'setup');
        final failure = error as DashboardLoadException;
        if (providerFails) {
          expect(failure.issue, DashboardSyncIssue.providerUnavailable);
          final stale = {..._priorWidgetRows, 'stale': '1'};
          expect(calls, ['markStale', 'updateWidget']);
          expect(capture.widgetData, stale);
          expect(capture.redraws, [stale]);
        } else {
          expect(failure.details, 'Connection changed during refresh.');
          expect(calls, isEmpty);
          expect(capture.widgetData, _priorWidgetRows);
          expect(capture.redraws, isEmpty);
        }
      });
    }
    for (final rejectStamp in [false, true]) {
      final boundary = rejectStamp ? 'stamp' : 'reread';
      test(
        'retired Cursor plan $boundary preserves the newer widget and watch',
        () async {
          const id = ProviderConnections.cursorPlan;
          const sibling = ProviderConnections.openAiPlatform;
          final secure = FakeSecureStorage();
          final foreground = SecureProviderCredentialStore(
            storage: secure,
            platform: bridge.platform('ui'),
          );
          await foreground.writeSecret(id, 'synthetic-old-session');
          if (rejectStamp)
            await foreground.writeSecret(sibling, 'synthetic-key');
          final oldVersion = (await foreground.readVersion(id))!;
          final reachedBoundary = Completer<void>();
          final resumeBoundary = Completer<void>();
          final released = Completer<void>();
          final resumeOld = Completer<void>();
          final siblingReleased = Completer<void>();
          final platform = ObservingCachePlatform(bridge.platform('old'));
          int? oldEra;
          var admitted = false;
          var emptyCache = false;
          var siblingStored = false;
          var validAfterRelease = false;
          bool? selectionValid;
          platform.onComplete = (method, arguments, result) async {
            if (arguments['connection'] == sibling.storageKey) {
              if (method == 'writeSnapshot') {
                siblingStored = (result as Map)['status'] == 'stored';
              }
              if (method == 'releaseFetch') siblingReleased.complete();
            }
            if (arguments['connection'] != id.storageKey) return;
            if (method == 'claimAutomatic')
              admitted = (result as Map)['admitted'] == true;
            if (method == 'stampFetch') oldEra = (result as Map)['era'] as int;
            if (method == 'releaseFetch') {
              released.complete();
              if (rejectStamp) await resumeOld.future;
            }
            if (method == 'valid' && released.isCompleted) {
              validAfterRelease = result == true;
            }
            if (method == 'readSnapshot' && arguments['forSelection'] == true) {
              selectionValid = (result as Map)['valid'] as bool;
            }
            if (method == 'readSnapshot' && arguments['forSelection'] != true) {
              final pair = result as Map;
              emptyCache = pair['valid'] == true && pair['snapshot'] == null;
            }
          };
          platform.beforeInvoke = (method, arguments) async {
            if (arguments['connection'] != id.storageKey ||
                reachedBoundary.isCompleted) {
              return;
            }
            final atBoundary =
                rejectStamp
                    ? method == 'stampFetch'
                    : method == 'readSnapshot' &&
                        arguments['forSelection'] == true;
            if (!atBoundary) return;
            reachedBoundary.complete();
            await resumeBoundary.future;
          };
          await SecurePhoneWidgetPreferenceStore().write(
            const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
          );
          await SecureWatchRingPreferenceStore().write(
            const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
          );
          final capture = _SurfaceCapture();
          final calls = _bindSurfaces(capture: capture);
          final failures = <(String, Object)>[];
          Future<void> run(ConnectionCachePlatform native, int usedPercent) =>
              providerSyncOnce(
                load:
                    (owner) => loadProviderSyncWork(
                      owner,
                      createLive:
                          () => PhoneLiveBindings.create(
                            secureStorage: secure,
                            cachePlatform: native,
                            openAiClient: OpenAiReportingClient(
                              http: ProviderReportingHttp(
                                transport: const _OpenAiReportingTransport(
                                  providerFails: false,
                                ),
                              ),
                            ),
                            cursorClient: CursorPlanClient(
                              http: ProviderReportingHttp(
                                transport: _CursorPlanTransport(usedPercent),
                              ),
                            ),
                          ),
                      readWindows: (_) => const [],
                    ),
                logFailure: (step, error, _) => failures.add((step, error)),
              );
          final old = run(platform, 40);
          final finishedEarly = old.then<void>((_) {
            throw StateError(
              'Old load finished before its held cache operation.',
            );
          });
          try {
            await Future.any([reachedBoundary.future, finishedEarly]);
            expect(admitted, isTrue);
            expect(emptyCache, isTrue);
            expect(released.isCompleted, !rejectStamp);
            if (rejectStamp) {
              await Future.any([siblingReleased.future, finishedEarly]);
              expect(siblingStored, isTrue);
            } else {
              expect(validAfterRelease, isTrue);
              expect(oldEra, isNotNull);
            }
            expect(calls, isEmpty);

            await foreground.writeSecret(id, 'synthetic-new-session');
            if (rejectStamp) {
              resumeBoundary.complete();
              await Future.any([released.future, finishedEarly]);
              expect(oldEra, isNull);
            }
            await run(bridge.platform('new'), 70);
            expect(failures, isEmpty);
            final acceptedWidget = Map.of(capture.widgetData);
            expect(acceptedWidget['row_count'], 1);
            expect(acceptedWidget['row_0_percent'], '30% left');
            expect(acceptedWidget['stale'], '0');
            expect(_watchUsage(capture.watchSummaries.single), {
              cursorOwnPoolId: 70,
            });

            if (!resumeBoundary.isCompleted) resumeBoundary.complete();
            resumeOld.complete();
            await old;
            expect(selectionValid, rejectStamp ? isNull : isFalse);
            expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
            expect(capture.widgetData, acceptedWidget);
            expect(capture.redraws, [acceptedWidget]);
            final (step, error) = failures.single;
            expect(step, 'setup');
            final failure = error as DashboardLoadException;
            expect(failure.details, 'Connection changed during refresh.');
            expect(
              failure.connectionVersions[id.storageKey],
              oldVersion.values,
            );
            expect(failure.snapshotOrdering[id.storageKey]?.attemptEra, oldEra);
            if (rejectStamp) {
              expect(
                failure.snapshotOrdering[sibling.storageKey]?.payload,
                isNotNull,
              );
            }
          } finally {
            if (!resumeBoundary.isCompleted) resumeBoundary.complete();
            if (!resumeOld.isCompleted) resumeOld.complete();
            await old;
          }
        },
      );
    }
    for (final (newerWins, failedCheck, throwsValidation, outcome) in [
      (false, null, false, 'unchanged empty cache'),
      (true, null, false, 'newer snapshot'),
      (false, 1, true, 'unavailable selection validation'),
      (false, 2, false, 'rejected outer validation'),
      (false, 2, true, 'unavailable outer validation'),
    ]) {
      test('headless cadence failure settles with $outcome', () async {
        final innerConnection = failedCheck == 2;
        final id =
            innerConnection
                ? ProviderConnections.openAiPlatform
                : ProviderConnections.cursorPlan;
        final key = id.storageKey;
        final secure = FakeSecureStorage();
        final credentials = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await credentials.writeSecret(id, 'synthetic-session');
        final version = (await credentials.readVersion(id))!;
        final released = Completer<void>();
        final resume = Completer<void>();
        final older = ObservingCachePlatform(bridge.platform('failed'));
        String? emptyCacheOrder;
        Object? admissionVersion;
        Map<String, Object?>? failedValidation;
        var selectionChecks = 0;
        final validationResults = <Object?>[];
        var stampAttempts = 0;
        var requests = 0;
        older.beforeInvoke = (method, arguments) async {
          if (method == 'validAll' &&
              (arguments['emptyCacheOrders'] as Map?)?[key] != null) {
            if (++selectionChecks == failedCheck) {
              failedValidation = Map.of(arguments);
              if (throwsValidation) {
                throw StateError('Synthetic order validation failure.');
              }
              // Let the inner repository confirm the failure. The next
              // validation belongs to the link handling it as a fallback.
              arguments['rejectValidation'] = true;
            }
          }
          if (arguments['connection'] != key) return;
          if (method == 'stampFetch') stampAttempts++;
          if (method != 'claimAutomatic') return;
          admissionVersion = arguments['expected'];
          // Queue the fault and reset around just this native claim.
          await Future.wait([
            bridge.invoke('test', 'failCommit', {'value': true}),
            bridge.invoke('failed', method, arguments),
            bridge.invoke('test', 'failCommit', {'value': false}),
          ]);
        };
        older.onComplete = (method, arguments, result) async {
          if (method == 'validAll' &&
              (arguments['emptyCacheOrders'] as Map?)?[key] != null) {
            validationResults.add(result);
          }
          if (arguments['connection'] != key) return;
          if (method == 'readSnapshot' && arguments['forSelection'] != true) {
            final pair = result as Map;
            if (pair['valid'] == true && pair['snapshot'] == null) {
              emptyCacheOrder = pair['order'] as String?;
            }
          }
          if (method != 'releaseFetch') return;
          released.complete();
          await resume.future;
        };
        PhoneLiveBindings bindings(
          ConnectionCachePlatform platform,
          _CursorPlanTransport transport,
        ) => PhoneLiveBindings.create(
          secureStorage: secure,
          cachePlatform: platform,
          cursorClient: CursorPlanClient(
            http: ProviderReportingHttp(transport: transport),
          ),
          openAiClient: OpenAiReportingClient(
            http: ProviderReportingHttp(
              transport: _OpenAiReportingTransport(
                providerFails: true,
                onRequest: () => requests++,
              ),
            ),
          ),
        );

        await SecurePhoneWidgetPreferenceStore().write(
          const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
        );
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
        );
        final capture = _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        Future<void> run(PhoneLiveBindings live) => providerSyncOnce(
          load:
              (owner) => loadProviderSyncWork(
                owner,
                createLive: () => live,
                readWindows: (_) => const [],
              ),
          logFailure: (step, error, _) => failures.add((step, error)),
        );
        final observations = <ConnectionReportingUpdate>[];
        final failed = bindings(
          older,
          _CursorPlanTransport(40, onRequest: () => requests++),
        );
        final old = run(
          PhoneLiveBindings(
            credentialStore: failed.credentialStore,
            codexAccountService: failed.codexAccountService,
            claudeAccountService: failed.claudeAccountService,
            repository: _ObservedRepository(
              failed.repository,
              observations.add,
            ),
          ),
        );

        try {
          await Future.any([
            released.future,
            old.then<void>((_) {
              throw StateError('Cadence failure settled before release.');
            }),
          ]);
          expect(admissionVersion, version.values);
          expect(emptyCacheOrder, isNotNull);
          expect(calls, isEmpty);

          if (newerWins) {
            final newer = ObservingCachePlatform(bridge.platform('newer'));
            Object? write;
            newer.onComplete = (method, arguments, result) {
              if (method == 'writeSnapshot' && arguments['connection'] == key) {
                write = result;
              }
            };
            await run(bindings(newer, const _CursorPlanTransport(70)));
            expect(write, containsPair('status', 'stored'));
            expect(
              (await credentials.readVersion(id))?.sameCache(version),
              isTrue,
            );
            expect(failures, isEmpty);
            expect(capture.widgetData['row_0_percent'], '30% left');
            expect(capture.widgetData['stale'], '0');
            expect(_watchUsage(capture.watchSummaries.single), {
              cursorOwnPoolId: 70,
            });
          }

          final published = Map.of(capture.widgetData);
          resume.complete();
          await old;
          expect(stampAttempts, 0);
          expect(requests, 0);
          expect(observations, isEmpty);
          final (step, error) = failures.single;
          expect(step, 'setup');
          final failure = error as DashboardLoadException;
          expect(failure.connectionVersions[key], version.values);
          expect(failure.snapshotOrdering[key]?.attemptEra, isNull);
          expect(
            failure.snapshotOrdering[key]?.emptyCacheOrder,
            emptyCacheOrder,
          );
          expect(failure.issue, DashboardSyncIssue.credentialUnavailable);
          final feedback = failure.reportingOutcomes.single;
          expect(feedback.connection, id);
          expect(feedback.category, ReportingOutcomeCategory.localReadFailure);
          expect(feedback.source, ReportingOutcomeSource.local);
          expect(feedback.credentialVersion?.values, version.values);
          if (newerWins || failedCheck != null) {
            expect(failure.snapshotOrdering[key]?.selectionUnverified, isTrue);
            if (failedCheck != null) {
              expect(selectionChecks, failedCheck);
              expect(validationResults, [
                if (innerConnection) true,
                if (!throwsValidation) false,
              ]);
              expect(failedValidation, isNotNull);
              expect(
                await bridge.invoke('reader', 'validAll', failedValidation!),
                isTrue,
              );
              expect(calls, isEmpty);
            } else {
              expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
            }
            expect(await failed.repository.isFailureCurrent(failure), isFalse);
            expect(capture.widgetData, published);
            expect(capture.redraws, [if (newerWins) published]);
          } else {
            expect(calls, ['markStale', 'updateWidget']);
            final stale = {..._priorWidgetRows, 'stale': '1'};
            expect(capture.widgetData, stale);
            expect(capture.redraws, [stale]);
          }
        } finally {
          if (!resume.isCompleted) resume.complete();
          await old;
        }
      });
    }
    test(
      'an unverified reporting key read cannot mark newer rows STALE',
      () async {
        const id = ProviderConnections.openAiPlatform;
        final key = id.storageKey;
        final budgetId = 'budget.$key.today';
        final secure = FakeSecureStorage();
        final credentials = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('newer'),
        );
        await credentials.writeSecret(id, 'synthetic-reporting-key');
        await SecureAlertThresholdPreferenceStore().write(
          AlertThresholdPreferences(
            connections: {
              key: const ConnectionAlertThresholds(
                budget: ConnectionBudget(today: 1000),
              ),
            },
          ),
        );
        await SecurePhoneWidgetPreferenceStore().write(
          PhoneWidgetPreferences(selectedIds: [budgetId]),
        );
        await SecureWatchRingPreferenceStore().write(
          WatchRingPreferences(selectedIds: [budgetId]),
        );

        final older = ObservingCachePlatform(bridge.platform('older'));
        final released = Completer<void>();
        final resume = Completer<void>();
        var failedReads = 0;
        older.beforeInvoke = (method, arguments) {
          if (arguments['connection'] == key &&
              method == 'acquire' &&
              arguments['action'] == 'read') {
            failedReads++;
            throw StateError('Synthetic reporting credential read failure.');
          }
        };
        older.onComplete = (method, arguments, _) async {
          if (arguments['connection'] == key && method == 'releaseFetch') {
            released.complete();
            await resume.future;
          }
        };

        final capture = _SurfaceCapture();
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        PhoneLiveBindings bindings(
          ConnectionCachePlatform platform, {
          void Function()? onRequest,
        }) => PhoneLiveBindings.create(
          secureStorage: secure,
          cachePlatform: platform,
          openAiClient: OpenAiReportingClient(
            http: ProviderReportingHttp(
              transport: _OpenAiReportingTransport(
                providerFails: false,
                onRequest: onRequest,
              ),
            ),
          ),
        );
        Future<void> run(PhoneLiveBindings live) => providerSyncOnce(
          load:
              (owner) => loadProviderSyncWork(
                owner,
                createLive: () => live,
                readWindows: (_) => const [],
              ),
          logFailure: (step, error, _) => failures.add((step, error)),
        );

        var oldRequests = 0;
        final oldLive = bindings(older, onRequest: () => oldRequests++);
        final old = run(oldLive);
        try {
          await Future.any([
            released.future,
            old.then<void>((_) {
              throw StateError('Reporting load finished before release.');
            }),
          ]);
          await run(bindings(bridge.platform('newer')));
          expect(failures, isEmpty);
          expect(_watchUsage(capture.watchSummaries.single), {budgetId: 0});
          expect(capture.widgetData['row_count'], 1);
          expect(capture.widgetData['stale'], '0');
          final published = Map.of(capture.widgetData);

          resume.complete();
          await old;
          final (step, error) = failures.single;
          expect(step, 'setup');
          final failure = error as DashboardLoadException;
          expect(failure.issue, DashboardSyncIssue.credentialUnavailable);
          final outcome = failure.reportingOutcomes.single;
          expect(outcome.connection, id);
          expect(outcome.category, ReportingOutcomeCategory.localReadFailure);
          expect(outcome.source, ReportingOutcomeSource.local);
          expect(outcome.credentialVersion, isNull);
          expect(failure.snapshotOrdering[key]?.selectionUnverified, isTrue);
          expect(await oldLive.repository.isFailureCurrent(failure), isFalse);
          expect(failedReads, 1);
          expect(oldRequests, 0);
          expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
          expect(capture.widgetData, published);
          expect(capture.redraws, [published]);
        } finally {
          if (!resume.isCompleted) resume.complete();
          await old;
        }
      },
    );
    for (final (preFetch, replyThrows) in [
      (false, false),
      (false, true),
      (true, true),
    ]) {
      final fault = replyThrows ? 'throws' : 'rejects the lease';
      final stage = preFetch ? 'pre-fetch' : 'final';
      final outcome = preFetch ? 'after a failed cache read' : 'after storing';
      final scenario = '$stage reporting fetch validation $fault $outcome';
      test(scenario, () async {
        const id = ProviderConnections.openAiPlatform;
        final key = id.storageKey;
        final budgetId = 'budget.$key.today';
        final secure = FakeSecureStorage();
        final credentials = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await credentials.writeSecret(id, 'synthetic-reporting-key');
        final version = (await credentials.readVersion(id))!;
        await SecureAlertThresholdPreferenceStore().write(
          AlertThresholdPreferences(
            connections: {
              key: const ConnectionAlertThresholds(
                budget: ConnectionBudget(today: 1000),
              ),
            },
          ),
        );
        await SecurePhoneWidgetPreferenceStore().write(
          PhoneWidgetPreferences(selectedIds: [budgetId]),
        );
        await SecureWatchRingPreferenceStore().write(
          WatchRingPreferences(selectedIds: [budgetId]),
        );

        final older = ObservingCachePlatform(bridge.platform('old'));
        Object? writeResult;
        Object? writeStamp;
        Object? validation;
        var cacheReadFailed = false;
        bool isFaultBoundary(String method, Map<String, Object?> arguments) =>
            method == 'validFetch' &&
            arguments['connection'] == key &&
            (preFetch
                ? cacheReadFailed && validation == null
                : writeResult != null);
        older.beforeInvoke = (method, arguments) async {
          if (preFetch &&
              method == 'readSnapshot' &&
              arguments['connection'] == key) {
            cacheReadFailed = true;
            throw StateError('Synthetic paired cache read failure.');
          }
          if (isFaultBoundary(method, arguments) && !replyThrows) {
            await bridge.invoke('old', 'detach', {});
          }
        };
        older.onComplete = (method, arguments, result) {
          if (method == 'writeSnapshot' && arguments['connection'] == key) {
            writeStamp = arguments['stamp'];
            writeResult = result;
          }
          if (isFaultBoundary(method, arguments)) {
            validation = result;
            if (replyThrows) throw StateError('Synthetic fetch reply failure.');
          }
        };

        final capture = _SurfaceCapture();
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        final reachedFailure = Completer<void>();
        final resumeFailure = Completer<void>();
        var requests = 0;
        Future<void> run(
          ConnectionCachePlatform platform, {
          bool hold = false,
        }) => providerSyncOnce(
          load: (owner) async {
            try {
              return await loadProviderSyncWork(
                owner,
                createLive:
                    () => PhoneLiveBindings.create(
                      secureStorage: secure,
                      cachePlatform: platform,
                      openAiClient: OpenAiReportingClient(
                        http: ProviderReportingHttp(
                          transport: _OpenAiReportingTransport(
                            providerFails: false,
                            onRequest: () => requests++,
                          ),
                        ),
                      ),
                    ),
                readWindows: (_) => const [],
              );
            } catch (_) {
              if (hold) {
                reachedFailure.complete();
                await resumeFailure.future;
              }
              rethrow;
            }
          },
          logFailure: (step, error, _) => failures.add((step, error)),
        );

        final old = run(older, hold: true);
        try {
          await Future.any([
            reachedFailure.future,
            old.then<void>((_) {
              throw StateError('Old load finished without a setup failure.');
            }),
          ]);
          expect(cacheReadFailed, preFetch);
          expect(writeStamp, preFetch ? isNull : isA<String>());
          expect(
            writeResult,
            preFetch ? isNull : containsPair('status', 'stored'),
          );
          expect(validation, replyThrows);
          expect(requests, preFetch ? 0 : greaterThan(0));

          await bridge.invoke('test', 'setClock', {'value': 3600000});
          final newer = ObservingCachePlatform(bridge.platform('new'));
          Object? newWrite;
          newer.onComplete = (method, arguments, result) {
            if (method == 'writeSnapshot' && arguments['connection'] == key) {
              newWrite = result;
            }
          };
          await run(newer);
          expect(failures, isEmpty);
          expect(newWrite, containsPair('status', 'stored'));
          final publishedWidget = Map.of(capture.widgetData);
          final publishedWatch = capture.watchSummaries.single;
          expect(publishedWidget['row_count'], 1);
          expect(publishedWidget['stale'], '0');
          expect(_watchUsage(publishedWatch), {budgetId: 0});

          resumeFailure.complete();
          await old;
          expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
          expect(capture.widgetData, publishedWidget);
          expect(capture.redraws, [publishedWidget]);
          expect(capture.watchSummaries, [publishedWatch]);
          final (step, error) = failures.single;
          expect(step, 'setup');
          final failure = error as DashboardLoadException;
          expect(failure.connectionVersions[key], version.values);
          expect(failure.snapshotOrdering[key]?.selectionUnverified, isTrue);
          expect(failure.reportingOutcomes, isEmpty);
          expect(
            await bridge.invoke('reader', 'validAll', {
              'versions': failure.connectionVersions,
            }),
            isTrue,
          );
        } finally {
          if (!resumeFailure.isCompleted) resumeFailure.complete();
          await old;
        }
      });
    }
    for (final duringFeedback in [true, false]) {
      final stage = duringFeedback ? 'early feedback' : 'final selection';
      test(
        'a Cursor validation exception during $stage settles once',
        () async {
          const id = ProviderConnections.cursorPlan;
          final key = id.storageKey;
          final secure = FakeSecureStorage();
          final credentials = SecureProviderCredentialStore(
            storage: secure,
            platform: bridge.platform('ui'),
          );
          await credentials.writeSecret(id, 'synthetic-session');
          final version = (await credentials.readVersion(id))!;
          await SecurePhoneWidgetPreferenceStore().write(
            const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
          );
          await SecureWatchRingPreferenceStore().write(
            const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
          );

          final capture = _SurfaceCapture();
          final calls = _bindSurfaces(capture: capture);
          final failures = <(String, Object)>[];
          Future<void> run(ConnectionCachePlatform platform, int usage) =>
              providerSyncOnce(
                load:
                    (owner) => loadProviderSyncWork(
                      owner,
                      createLive:
                          () => PhoneLiveBindings.create(
                            secureStorage: secure,
                            cachePlatform: platform,
                            cursorClient: CursorPlanClient(
                              http: ProviderReportingHttp(
                                transport: _CursorPlanTransport(usage),
                              ),
                            ),
                          ),
                      readWindows: (_) => const [],
                    ),
                logFailure: (step, error, _) => failures.add((step, error)),
              );

          await run(bridge.platform('seed'), 40);
          expect(failures, isEmpty);
          expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
          final priorWidget = Map.of(capture.widgetData);
          final priorWatch = capture.watchSummaries.single;
          expect(priorWidget['row_0_percent'], '60% left');
          expect(priorWidget['stale'], '0');
          expect(_watchUsage(priorWatch), {cursorOwnPoolId: 40});
          // Android admits the send with the published report's credential
          // and cache ordering.
          final sendProof = Map<String, Object?>.from(
            capture.watchSelections.single!,
          );
          expect((sendProof['versions'] as Map)[key], version.values);
          expect(sendProof['payloadOrders'], contains(key));
          expect(await bridge.invoke('reader', 'validAll', sendProof), isTrue);
          calls.clear();
          await bridge.invoke('test', 'setClock', {'value': 3600000});

          final native = ObservingCachePlatform(bridge.platform('headless'));
          var checks = 0;
          Object? stamped;
          Object? write;
          Map<String, Object?>? interruptedProof;
          Object? interruptedResult;
          native.onComplete = (method, arguments, result) {
            if (arguments['connection'] == key) {
              if (method == 'stampFetch') stamped = result;
              if (method == 'writeSnapshot') write = result;
            }
            if (method != 'validAll' ||
                (arguments['payloadOrders'] as Map?)?[key] == null ||
                ++checks != (duringFeedback ? 1 : 2)) {
              return;
            }
            interruptedProof = Map.of(arguments);
            interruptedResult = result;
            throw StateError('Synthetic native validation reply failure.');
          };
          await run(native, 70);

          expect(stamped, containsPair('stamp', isA<String>()));
          expect(write, containsPair('status', 'stored'));
          expect(interruptedResult, isTrue);
          final proof = interruptedProof!;
          expect((proof['versions'] as Map)[key], version.values);
          expect(await bridge.invoke('reader', 'validAll', proof), isTrue);
          if (duringFeedback) {
            expect(checks, greaterThan(1));
            expect(failures, isEmpty);
            expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
            expect(capture.widgetData['row_0_percent'], '30% left');
            expect(capture.widgetData['stale'], '0');
            expect(capture.redraws, [priorWidget, capture.widgetData]);
            expect(capture.watchSummaries, hasLength(2));
            expect(_watchUsage(capture.watchSummaries.last), {
              cursorOwnPoolId: 70,
            });
          } else {
            expect(checks, 2);
            final (step, error) = failures.single;
            expect(step, 'setup');
            final failure = error as DashboardLoadException;
            expect(failure.details, 'Connection changed during refresh.');
            expect(failure.connectionVersions[key], version.values);
            expect(failure.snapshotOrdering[key]?.selectionUnverified, isTrue);
            expect(calls, isEmpty);
            expect(capture.widgetData, priorWidget);
            expect(capture.redraws, [priorWidget]);
            expect(capture.watchSummaries, [priorWatch]);
          }
        },
      );
    }
    test(
      'a validation error on a retired load preserves the corrected surfaces',
      () async {
        const id = ProviderConnections.cursorPlan;
        final key = id.storageKey;
        final secure = FakeSecureStorage();
        final foreground = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await foreground.writeSecret(id, 'synthetic-session');
        final version = (await foreground.readVersion(id))!;
        final initial = DateTime.utc(2026, 1, 1);
        Future<void> setClock(DateTime at) async {
          await bridge.invoke('test', 'setClock', {
            'value': at.millisecondsSinceEpoch,
          });
        }

        await setClock(initial);
        final reachedReread = Completer<void>();
        final resumeReread = Completer<void>();
        final older = ObservingCachePlatform(bridge.platform('old'));
        var selectionReads = 0;
        Map<String, Object?>? failedValidation;
        older.beforeInvoke = (method, arguments) async {
          if (method == 'validAll' &&
              selectionReads == 2 &&
              failedValidation == null) {
            failedValidation = arguments;
            throw StateError('Synthetic order validation failure.');
          }
          if (arguments['connection'] != key) return;
          if (method == 'stampFetch') {
            // Keep the cadence anchor early enough to admit the corrected run.
            await setClock(initial.add(const Duration(days: 1)));
          }
          if (method == 'readSnapshot' && arguments['forSelection'] == true) {
            if (++selectionReads != 2) return;
            reachedReread.complete();
            await resumeReread.future;
          }
        };
        final corrected = ObservingCachePlatform(bridge.platform('corrected'));
        Object? correctedWrite;
        corrected.beforeInvoke = (method, arguments) async {
          if (method == 'writeSnapshot' && arguments['connection'] == key)
            await bridge.invoke('test', 'failCommit', {'value': true});
        };
        corrected.onComplete = (method, arguments, result) async {
          if (method != 'writeSnapshot' || arguments['connection'] != key) {
            return;
          }
          correctedWrite = result;
          await bridge.invoke('test', 'failCommit', {'value': false});
        };
        await SecurePhoneWidgetPreferenceStore().write(
          const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
        );
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
        );
        final capture = _SurfaceCapture();
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        Future<void> run(ConnectionCachePlatform platform, int usedPercent) =>
            providerSyncOnce(
              load:
                  (owner) => loadProviderSyncWork(
                    owner,
                    createLive:
                        () => PhoneLiveBindings.create(
                          secureStorage: secure,
                          cachePlatform: platform,
                          cursorClient: CursorPlanClient(
                            http: ProviderReportingHttp(
                              transport: _CursorPlanTransport(usedPercent),
                            ),
                          ),
                        ),
                    readWindows: (_) => const [],
                  ),
              logFailure: (step, error, _) => failures.add((step, error)),
            );
        final old = run(older, 40);
        try {
          await Future.any([
            reachedReread.future,
            old.then<void>((_) {
              throw StateError(
                'Old load finished before its selection reread.',
              );
            }),
          ]);
          await setClock(initial.add(const Duration(hours: 1)));
          await run(corrected, 70);
          expect(correctedWrite, containsPair('status', 'storageFailure'));
          expect(correctedWrite, containsPair('minimumEra', 1));
          expect(
            (await foreground.readVersion(id))?.sameCache(version),
            isTrue,
          );
          expect(failures, isEmpty);
          final published = Map.of(capture.widgetData);
          expect(published['row_0_percent'], '30% left');
          expect(published['stale'], '0');
          expect(_watchUsage(capture.watchSummaries.single), {
            cursorOwnPoolId: 70,
          });

          resumeReread.complete();
          await old;
          expect(calls, ['syncWatchSummary', 'publish', 'updateWidget']);
          expect(capture.widgetData, published);
          expect(capture.redraws, [published]);
          final (step, error) = failures.single;
          expect(step, 'setup');
          final failure = error as DashboardLoadException;
          expect(failure.details, 'Connection changed during refresh.');
          expect(failure.connectionVersions[key], version.values);
          final order = failure.snapshotOrdering[key]!;
          expect(order.attemptEra, 0);
          expect(order.payload?.era, 0);
          expect(order.selectionUnverified, isTrue);
          final validation = failedValidation!;
          expect(validation['attemptClockEras'], {key: 0});
          expect(
            await bridge.invoke('reader', 'validAll', {
              'versions': validation['versions'],
            }),
            isTrue,
          );
          expect(
            await bridge.invoke('reader', 'validAll', validation),
            isFalse,
          );
        } finally {
          if (!resumeReread.isCompleted) resumeReread.complete();
          await old;
          await bridge.invoke('test', 'failCommit', {'value': false});
        }
      },
    );
    for (final activate in [false, true]) {
      test('connection absence ownership guards late headless failure '
          '(activate: $activate)', () async {
        final secure = FakeSecureStorage();
        final foreground = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await foreground.writeSecret(
          ProviderConnections.cursorPlatform,
          'synthetic-b',
        );
        final transport = _HeldFailingTransport();
        final captured = Completer<void>();
        final release = Completer<void>();
        var staleWrites = 0;
        final failures = <String>[];
        final run = providerSyncOnce(
          load: (owner) async {
            try {
              return await loadProviderSyncWork(
                owner,
                createLive:
                    () => PhoneLiveBindings.create(
                      secureStorage: secure,
                      cachePlatform: bridge.platform('headless'),
                      cursorReportingClient: CursorPlatformClient(
                        http: ProviderReportingHttp(transport: transport),
                      ),
                    ),
              );
            } catch (_) {
              captured.complete();
              await release.future;
              rethrow;
            }
          },
          markWidgetStale: ({required isCurrent}) async {
            staleWrites++;
          },
          logFailure: (step, _, _) => failures.add(step),
        );
        try {
          await transport.started.future;
          transport.release.complete();
          await captured.future;
          if (activate)
            await foreground.writeSecret(
              ProviderConnections.cursorPlan,
              'synthetic-a',
            );
          release.complete();
          await run;
          expect(failures, ['setup']);
          expect(staleWrites, activate ? 0 : 1);
        } finally {
          if (!transport.release.isCompleted) transport.release.complete();
          if (!release.isCompleted) release.complete();
          await run;
        }
      });
    }
    test(
      'wholly skipped headless collection does not call surface plugins',
      () async {
        final live = PhoneLiveBindings.create(
          cachePlatform: bridge.platform('headless'),
        );
        final poll = AutomaticPollContext();
        poll.skipped['openai.platform'] = AutomaticPollSkipped(
          'openai.platform',
          CredentialVersion({}),
          DateTime.utc(2026, 11, 6),
        );
        final operation = await MemoryDataModeAuthority().begin();
        final work = await poll.run(
          () => loadProviderSyncWork(
            HeadlessLiveOwner(operation),
            watchRingStore: _WatchRead(() async => throw StateError('Skipped')),
            widgetStore: _WidgetRead(() async => throw StateError('Skipped')),
            createLive:
                () => PhoneLiveBindings(
                  credentialStore: live.credentialStore,
                  codexAccountService: live.codexAccountService,
                  claudeAccountService: live.claudeAccountService,
                  repository: ValueDashboardRepository(
                    DashboardSnapshot.empty(),
                  ),
                ),
          ),
        );
        // No channel handlers: a publication would reach a missing plugin.
        await work!.syncWatch();
        await work.syncWidget();
        await work.syncAlerts();
        expect(poll.whollySkipped, isTrue);
      },
    );
    // The recheck after acceptance decides: a widget refused its first frame
    // after the claim is owed one, and one framed since needs none.
    for (final (established, framed) in [
      (false, false),
      (true, true),
      (true, false),
      (false, true),
    ]) {
      final quiet = framed;
      final effect = switch ((established, framed)) {
        (true, true) => 'stays quiet',
        (false, true) => 'stays quiet once a widget was framed during the load',
        (true, false) => 'publishes for a widget still owed a frame',
        (false, false) => 'publishes the retained snapshot',
      };
      test('a cadence-denied upgrade $effect', () async {
        const id = ProviderConnections.cursorPlan;
        final secure = FakeSecureStorage();
        await SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        ).writeSecret(id, 'synthetic-session');
        final initial = DateTime.utc(2026, 1, 1);
        Future<void> setClock(DateTime at) async {
          await bridge.invoke('test', 'setClock', {
            'value': at.millisecondsSinceEpoch,
          });
        }

        await SecurePhoneWidgetPreferenceStore().write(
          const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
        );
        final capture = _SurfaceCapture();
        final replies = <String, Object?>{};
        final calls = _bindSurfaces(capture: capture, replies: replies);
        final failures = <(String, Object)>[];
        var requests = 0;
        final poll = AutomaticPollContext();
        Future<void> run(String engine, {AutomaticPollContext? context}) {
          Future<void> sync() => providerSyncOnce(
            load:
                (owner) => loadProviderSyncWork(
                  owner,
                  createLive:
                      () => PhoneLiveBindings.create(
                        secureStorage: secure,
                        cachePlatform: bridge.platform(engine),
                        cursorClient: CursorPlanClient(
                          http: ProviderReportingHttp(
                            transport: _CursorPlanTransport(
                              40,
                              onRequest: () => requests++,
                            ),
                          ),
                        ),
                      ),
                  readWindows: (_) => const [],
                ),
            logFailure: (step, error, _) => failures.add((step, error)),
          );
          return context == null ? sync() : context.run(sync);
        }

        await setClock(initial);
        await run('v9');
        final provided = requests;
        expect(provided, greaterThan(0));
        expect(capture.widgetData['row_0_percent'], '60% left');

        // v10 starts with the v9 untagged rows and no publication record.
        capture.widgetData
          ..clear()
          ..addAll(_priorWidgetRows);
        capture.redraws.clear();
        calls.clear();
        replies.addAll({
          'beginLoad': {
            'load': 1,
            'settingsRevision': 0,
            'observed': 0,
            'established': established,
          },
          'accept': true,
          'established': framed,
          'issue': 1,
        });
        await setClock(initial.add(const Duration(minutes: 1)));
        await run('v10', context: poll);
        expect(poll.whollySkipped, isTrue);
        expect(requests, provided);
        expect(failures, isEmpty);
        if (quiet) {
          expect(calls, ['beginLoad', 'accept', 'established']);
          expect(capture.widgetData, _priorWidgetRows);
          expect(capture.redraws, isEmpty);
        } else {
          expect(calls, [
            'beginLoad',
            'accept',
            'established',
            'issue',
            'publish',
            'updateWidget',
          ]);
          expect(capture.widgetData['row_0_percent'], '60% left');
          expect(capture.widgetData['row_count'], 1);
          expect(capture.widgetData['stale'], '0');
          expect(capture.widgetData['ticket'], 1);
          expect(capture.redraws, [capture.widgetData]);
        }
      });
    }
    // A cadence-denied load still publishes the retained watch summary when
    // the desired Data Item is not established for the current generation.
    for (final watchEstablished in [false, true]) {
      final effect =
          watchEstablished
              ? 'leaves an established watch summary'
              : 'republishes a watch summary a transition left owed';
      test('a cadence-denied load $effect', () async {
        const id = ProviderConnections.cursorPlan;
        final secure = FakeSecureStorage();
        await SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        ).writeSecret(id, 'synthetic-session');
        final initial = DateTime.utc(2026, 1, 1);
        Future<void> setClock(DateTime at) async {
          await bridge.invoke('test', 'setClock', {
            'value': at.millisecondsSinceEpoch,
          });
        }

        final capture = _SurfaceCapture();
        final replies = <String, Object?>{};
        final calls = _bindSurfaces(capture: capture, replies: replies);
        final failures = <(String, Object)>[];
        var requests = 0;
        final poll = AutomaticPollContext();
        Future<void> run(String engine, {AutomaticPollContext? context}) {
          Future<void> sync() => providerSyncOnce(
            load:
                (owner) => loadProviderSyncWork(
                  owner,
                  createLive:
                      () => PhoneLiveBindings.create(
                        secureStorage: secure,
                        cachePlatform: bridge.platform(engine),
                        cursorClient: CursorPlanClient(
                          http: ProviderReportingHttp(
                            transport: _CursorPlanTransport(
                              40,
                              onRequest: () => requests++,
                            ),
                          ),
                        ),
                      ),
                  readWindows: (_) => const [],
                ),
            logFailure: (step, error, _) => failures.add((step, error)),
          );
          return context == null ? sync() : context.run(sync);
        }

        await setClock(initial);
        await run('v9');
        final provided = requests;
        expect(provided, greaterThan(0));

        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
        );
        calls.clear();
        capture.watchSummaries.clear();
        capture.watchSelections.clear();
        replies.addAll({
          'beginLoad': {
            'load': 1,
            'settingsRevision': 0,
            'observed': 0,
            'established': true,
          },
          'accept': true,
          'established': true,
          'issue': 1,
          'watchSummaryEstablished': watchEstablished,
        });
        await setClock(initial.add(const Duration(minutes: 1)));
        await run('v10', context: poll);
        expect(poll.whollySkipped, isTrue);
        expect(requests, provided);
        expect(failures, isEmpty);
        expect(calls, contains('watchSummaryEstablished'));
        if (watchEstablished) {
          expect(calls, isNot(contains('syncWatchSummary')));
          expect(capture.watchSummaries, isEmpty);
        } else {
          expect(
            calls.where((call) => call == 'syncWatchSummary'),
            hasLength(1),
          );
          expect(_watchUsage(capture.watchSummaries.single), {
            cursorOwnPoolId: 40,
          });
          expect(capture.watchSelections.single, isNotNull);
        }
      });
    }
    test(
      'a late headless result reaches native with its load and settings and loses to a newer slot publication',
      () async {
        const id = ProviderConnections.cursorPlan;
        final secure = FakeSecureStorage();
        await SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        ).writeSecret(id, 'synthetic-session');
        await bridge.invoke('test', 'setClock', {
          'value': DateTime.utc(2026, 1, 1).millisecondsSinceEpoch,
        });
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
        );
        // The headless claim: launcher load 4, read at settled revision 2.
        const load = 4;
        final replies = <String, Object?>{
          'beginLoad': {
            'load': load,
            'settingsRevision': 2,
            'observed': 0,
            'established': true,
          },
          'accept': true,
          'established': true,
          'issue': 1,
        };
        final calls = _bindSurfaces(replies: replies);
        // Native admission as the shared engine applies it: only the accepted
        // load under the settled settings revision is ordered.
        var acceptedLoad = load;
        var settingsRevision = 2;
        final arrived = <Map<Object?, Object?>>[];
        final admitted = <Map<Object?, Object?>>[];
        final refused = <Map<Object?, Object?>>[];
        final reached = Completer<void>();
        final release = Completer<void>();
        const watchChannel = MethodChannel('app.wardpulse/watch_sync');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        messenger.setMockMethodCallHandler(watchChannel, (call) async {
          if (call.method != 'syncWatchSummary') {
            throw MissingPluginException();
          }
          final arguments = call.arguments as Map<Object?, Object?>;
          arrived.add(arguments);
          if (!reached.isCompleted) {
            // The headless send is held before admission.
            reached.complete();
            await release.future;
          }
          if (arguments['load'] != acceptedLoad ||
              arguments['settingsRevision'] != settingsRevision) {
            refused.add(arguments);
            throw PlatformException(code: 'watch_summary_superseded');
          }
          admitted.add(arguments);
          return null;
        });
        // The surface binding above detaches this handler after the test.

        final failures = <(String, Object)>[];
        final headless = providerSyncOnce(
          load:
              (owner) => loadProviderSyncWork(
                owner,
                createLive:
                    () => PhoneLiveBindings.create(
                      secureStorage: secure,
                      cachePlatform: bridge.platform('worker'),
                      cursorClient: CursorPlanClient(
                        http: ProviderReportingHttp(
                          transport: const _CursorPlanTransport(40),
                        ),
                      ),
                    ),
                readWindows: (_) => const [],
              ),
          logFailure: (step, error, _) => failures.add((step, error)),
        );
        await reached.future;
        final held = arrived.single;
        expect(held['load'], load);
        expect(held['settingsRevision'], 2);
        expect(
          _watchUsage(
            jsonDecode(held['payload'] as String) as Map<String, dynamic>,
          ),
          {cursorOwnPoolId: 40},
        );

        // A foreground slot save settles revision 3 and publishes it from a
        // newer accepted load while the headless result is held.
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: []),
        );
        settingsRevision = 3;
        acceptedLoad = load + 1;
        replies['beginLoad'] = {
          'load': load + 2,
          'settingsRevision': 3,
          'observed': 0,
          'established': true,
        };
        const foreground = PhoneWidgetPublicationInput(
          load: load + 1,
          settingsRevision: 3,
        );
        await foreground.run(
          () => const MethodChannelWatchSyncService().sync(
            DashboardSnapshot.empty(),
            const WatchRingPreferences(selectedIds: []),
          ),
        );
        expect(admitted.single['settingsRevision'], 3);

        // Released afterwards, the older headless result is refused. Rebuilt
        // with the saved ring choice under the settled revision, it still
        // loses to the newer accepted load, and a revision that settles no
        // further ends the retries.
        release.complete();
        await headless;
        expect(calls.where((call) => call == 'beginLoad'), hasLength(3));
        expect(arrived, hasLength(3));
        expect(refused, hasLength(2));
        expect(refused.first, same(held));
        expect(refused.last['load'], load);
        expect(refused.last['settingsRevision'], 3);
        final rebuilt = refused.last['payload'] as String;
        expect(
          _watchUsage(jsonDecode(rebuilt) as Map<String, dynamic>),
          isEmpty,
        );
        expect(admitted.single['load'], load + 1);
        expect(failures, isEmpty);
      },
    );
    // A save during a headless fetch refuses only the surfaces whose content
    // it may change; each is rebuilt from the report with the saved settings
    // and sent under the revision the save settles, after waiting for one in
    // flight. Native keeps the watch summary's authority across launcher-only
    // saves; every save retires launcher frames read before it.
    for (final (saved, inFlight) in [
      ('launcher-only', false),
      ('ring', false),
      ('alert-rule', false),
      ('alert-rule', true),
    ]) {
      test(
        'a headless report reaches both surfaces under the settled revision after the $saved save ${inFlight ? 'it waits for' : 'that settles'} during its fetch',
        () async {
          const id = ProviderConnections.cursorPlan;
          final secure = FakeSecureStorage();
          await SecureProviderCredentialStore(
            storage: secure,
            platform: bridge.platform('ui'),
          ).writeSecret(id, 'synthetic-session');
          await bridge.invoke('test', 'setClock', {
            'value': DateTime.utc(2026, 1, 1).millisecondsSinceEpoch,
          });
          await SecureWatchRingPreferenceStore().write(
            const WatchRingPreferences(selectedIds: [cursorOwnPoolId]),
          );
          await SecurePhoneWidgetPreferenceStore().write(
            const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
          );
          final capture = _SurfaceCapture();
          final calls = _bindSurfaces(capture: capture);
          // Native order as the shared engine applies it: the claim is launcher
          // load 4 at settled revision 2. Watch input holds from the revision
          // the last save that may change it began; launcher input only at the
          // settled revision.
          const load = 4;
          var settled = 2;
          var watchFloor = 2;
          var writing = false;
          var probes = 0;
          final arrived = <Map<Object?, Object?>>[];
          final admitted = <Map<Object?, Object?>>[];
          final issued = <Map<Object?, Object?>>[];
          final refusedFrames = <Map<Object?, Object?>>[];
          Future<void> write() async {
            if (saved == 'launcher-only') {
              await SecurePhoneWidgetPreferenceStore().write(
                const PhoneWidgetPreferences(selectedIds: []),
              );
            } else if (saved == 'ring') {
              await SecureWatchRingPreferenceStore().write(
                const WatchRingPreferences(selectedIds: []),
              );
            } else {
              // The report's 40% Cursor Models pool crosses the saved rule.
              await SecureAlertThresholdPreferenceStore().write(
                AlertThresholdPreferences(
                  connections: {
                    id.storageKey: const ConnectionAlertThresholds(
                      plan: AlertPercentThreshold(at: 30),
                    ),
                  },
                ),
              );
            }
          }

          final messenger =
              TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
          messenger.setMockMethodCallHandler(
            const MethodChannel('app.wardpulse/widget_publication'),
            (call) async {
              calls.add(call.method);
              final arguments =
                  call.arguments as Map<Object?, Object?>? ?? const {};
              switch (call.method) {
                case 'beginLoad':
                  return {
                    'load': load + probes++,
                    'settingsRevision': writing ? null : settled,
                    'observed': 0,
                    'established': true,
                  };
                case 'accept':
                  return true;
                case 'issue':
                  if (writing ||
                      arguments['load'] != load ||
                      arguments['settingsRevision'] != settled) {
                    refusedFrames.add(arguments);
                    return null;
                  }
                  issued.add(arguments);
                  return issued.length;
                case 'publish':
                  capture.widgetData.addAll(
                    Map<String, Object?>.from(arguments),
                  );
                  return true;
              }
              throw MissingPluginException();
            },
          );
          messenger.setMockMethodCallHandler(
            const MethodChannel('app.wardpulse/watch_sync'),
            (call) async {
              if (call.method != 'syncWatchSummary') {
                throw MissingPluginException();
              }
              final arguments = call.arguments as Map<Object?, Object?>;
              arrived.add(arguments);
              if (arrived.length == 1) {
                // The save begins after the report's settings were read and
                // before native admits its summary.
                if (saved != 'launcher-only') watchFloor = 3;
                if (inFlight) {
                  writing = true;
                } else {
                  await write();
                  settled = 3;
                }
              }
              final revision = arguments['settingsRevision'] as int;
              if (arguments['load'] != load ||
                  revision < watchFloor ||
                  revision > settled) {
                throw PlatformException(code: 'watch_summary_superseded');
              }
              admitted.add(arguments);
              return null;
            },
          );
          // The surface binding above detaches both handlers after the test.

          var waits = 0;
          final failures = <(String, Object)>[];
          await providerSyncOnce(
            load:
                (owner) => loadProviderSyncWork(
                  owner,
                  createLive:
                      () => PhoneLiveBindings.create(
                        secureStorage: secure,
                        cachePlatform: bridge.platform('worker'),
                        cursorClient: CursorPlanClient(
                          http: ProviderReportingHttp(
                            transport: const _CursorPlanTransport(40),
                          ),
                        ),
                      ),
                  readWindows: (_) => const [],
                  // The save in flight settles revision 4 during the wait.
                  awaitSettingsSave: () async {
                    waits++;
                    await write();
                    writing = false;
                    settled = 4;
                  },
                ),
            logFailure: (step, error, _) => failures.add((step, error)),
          );

          final revision = inFlight ? 4 : 3;
          expect(failures, isEmpty);
          expect(waits, inFlight ? 1 : 0);
          // The claim, then one probe per refusal; a save in flight is read
          // again once it settles.
          final probed =
              (saved == 'launcher-only' ? 2 : 3) + (inFlight ? 1 : 0);
          expect(calls.where((call) => call == 'beginLoad'), hasLength(probed));
          // A launcher-only save leaves the summary's authority alone; any
          // other is rebuilt with the saved settings.
          expect(arrived.first['settingsRevision'], 2);
          expect(admitted.single['load'], load);
          expect(
            admitted.single['settingsRevision'],
            saved == 'launcher-only' ? 2 : revision,
          );
          expect(arrived, hasLength(saved == 'launcher-only' ? 1 : 2));
          final summary = admitted.single['payload'] as String;
          expect(
            _watchUsage(jsonDecode(summary) as Map<String, dynamic>),
            saved == 'ring' ? isEmpty : {cursorOwnPoolId: 40},
          );
          // Only a summary rebuilt with the saved alert rules carries alerts.
          final claimed = arrived.first['payload'] as String;
          expect((jsonDecode(claimed) as Map)['alerts'], isEmpty);
          expect(
            (jsonDecode(summary) as Map)['alerts'],
            saved == 'alert-rule'
                ? [containsPair('severity', 'warning')]
                : isEmpty,
          );
          // Every save retires the claim's frame; it is rebuilt once.
          expect(refusedFrames.single['settingsRevision'], 2);
          expect(issued.single['load'], load);
          expect(issued.single['settingsRevision'], revision);
          expect(
            capture.widgetData['row_count'],
            saved == 'launcher-only' ? 0 : 1,
          );
          expect(capture.redraws, hasLength(1));
        },
      );
    }
    for (final change in ['kept', 'removed', 'replaced']) {
      final effect = change == 'kept' ? 'marks rows STALE' : 'skips STALE';
      test('late Live failure with $change credentials $effect', () async {
        final secure = FakeSecureStorage();
        const id = ProviderConnections.cursorPlatform;
        // The foreground isolate owns credential changes.
        final foreground = SecureProviderCredentialStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        await foreground.writeSecret(id, 'synthetic-saved-credential-0000');
        final transport = _HeldFailingTransport();
        final headless = _HeadlessRun();
        final run = headless.sync(
          () => PhoneLiveBindings.create(
            secureStorage: secure,
            cachePlatform: bridge.platform('headless'),
            cursorReportingClient: CursorPlatformClient(
              http: ProviderReportingHttp(transport: transport),
            ),
          ),
        );
        await transport.started.future;
        switch (change) {
          case 'removed':
            await foreground.deleteSecret(id);
          case 'replaced':
            await foreground.writeSecret(id, 'synthetic-new-credential-0000');
        }
        transport.release.complete();
        await run;
        // Admitted credentials and any captured absence both guard the failure.
        expect(headless.failures, ['setup']);
        expect(headless.staleWrites, change == 'kept' ? 1 : 0);
      });
    }
    test('a workspace replacement retires a waiting automatic retry', () async {
      const source = ProviderConnections.openRouterPlatform;
      const original = ScopedReportingCredential(
        scope: 'workspace-original',
        secret: 'synthetic-original',
      );
      const replacement = ScopedReportingCredential(
        scope: 'workspace-replacement',
        secret: 'synthetic-replacement',
      );
      final retryWaiting = Completer<void>();
      final resumeRetry = Completer<void>();
      final transport =
          _StubReportingTransport()
            ..response = const ProviderHttpResponse(
              statusCode: HttpStatus.tooManyRequests,
              headers: {'retry-after': '0'},
              body: '',
            );
      final platform = ObservingCachePlatform(
        bridge.platform('workspace-poll'),
      );
      var claims = 0;
      platform.beforeInvoke = (method, arguments) {
        if (method == 'claimAutomatic' &&
            arguments['connection'] == source.storageKey) {
          claims++;
        }
      };
      final storage = FakeSecureStorage();
      final settings = SecureProviderCredentialStore(
        platform: bridge.platform('workspace-settings'),
        storage: storage,
      );
      await settings.writeSecret(source, original.encode());
      final live = PhoneLiveBindings.create(
        cachePlatform: platform,
        secureStorage: storage,
        openRouterClient: OpenRouterReportingClient(
          http: ProviderReportingHttp(
            transport: transport,
            delay: (_) {
              if (!retryWaiting.isCompleted) retryWaiting.complete();
              return resumeRetry.future;
            },
          ),
        ),
      );
      final operation =
          await MethodChannelDataModeAuthority(platform: platform).begin();
      final poll = AutomaticPollContext(
        readInterval: () async => const Duration(minutes: 5),
      );
      final load = operation.run(
        () => poll.run(
          live.repository.load,
          enabledConnections: live.enabledConnections,
        ),
      );
      final retired = expectLater(load, throwsA(isA<DashboardLoadException>()));
      try {
        await Future.any([retryWaiting.future, retired]);
        expect(retryWaiting.isCompleted, isTrue);
        expect(transport.calls, 1);
        await settings.writeSecret(source, replacement.encode());
      } finally {
        resumeRetry.complete();
        await retired;
      }
      expect(await settings.readSecret(source), replacement.encode());
      expect(transport.calls, 1);
      expect(claims, 1);
    });

    test(
      'workspace polling retains the original report on access failure',
      () async {
        const source = ProviderConnections.openRouterPlatform;
        final transport =
            _StubReportingTransport()
              ..response = ProviderHttpResponse(
                statusCode: HttpStatus.ok,
                headers: const {},
                body:
                    File(
                      '../../fixtures/providers/openrouter/activity.json',
                    ).readAsStringSync(),
              );
        final storage = FakeSecureStorage();
        var now = DateTime.utc(2024, 3, 1, 1);
        PhoneLiveBindings createLive(String owner) => PhoneLiveBindings.create(
          secureStorage: storage,
          cachePlatform: bridge.platform(owner),
          clock: () => now,
          openRouterClient: OpenRouterReportingClient(
            http: ProviderReportingHttp(transport: transport),
          ),
        );
        final live = createLive('workspace-initial');
        await live.credentialStore.writeSecret(
          source,
          const ScopedReportingCredential(
            scope: 'workspace-example',
            secret: 'synthetic-management-key',
          ).encode(),
        );
        final poll = AutomaticPollContext(
          readInterval: () async => const Duration(minutes: 5),
        );
        final first = await poll.run(
          live.repository.load,
          enabledConnections: live.enabledConnections,
        );
        final account = first.accounts.single;
        expect(poll.attempted, {source.storageKey});
        expect(account.lastSuccessfulSyncAt, now);
        expect(account.buckets.map((bucket) => bucket.requests), [5, null, 0]);

        now = now.add(const Duration(days: 1));
        transport.response = const ProviderHttpResponse(
          statusCode: HttpStatus.forbidden,
          headers: {},
          body: '{}',
        );
        final freshEngine = createLive('workspace-recovery');
        final retained = await freshEngine.repository.load();
        expect(retained.syncIssue, DashboardSyncIssue.permissionDenied);
        expect(retained.accounts.single.status, ProviderStatus.stale);
        expect(
          retained.accounts.single.lastSuccessfulSyncAt,
          account.lastSuccessfulSyncAt,
        );
        expect(
          retained.accounts.single.usageCoverage?.toJson(),
          account.usageCoverage?.toJson(),
        );
        expect(
          retained.accounts.single.buckets.map((bucket) => bucket.requests),
          [5, null, 0],
        );
        expect(transport.calls, 2);
      },
    );

    final routes = livePhoneConnections();
    final catalogue = providerConnectionCatalog().where(
      (row) =>
          routes.contains(row.id) &&
          shippedBudgetDeclarations.automaticPollMinimumOf(row.id.storageKey) !=
              null,
    );
    for (final (row, credential) in [
      for (final row in catalogue)
        (row, 'synthetic-saved-credential-000000000000000000'),
      (
        catalogue.firstWhere(
          (row) => row.id == ProviderConnections.anthropicPlatform,
        ),
        'sk-ant-admin01-synthetic',
      ),
    ]) {
      test(
        'headless records ${row.id.storageKey}${credential.startsWith('sk-ant-admin') ? ' local rejection' : ''} before a failed snapshot load',
        () async {
          final secure = FakeSecureStorage();
          final platform = bridge.platform('collection');
          final now = DateTime.utc(2026, 11, 5, 12);
          if (row.id == ProviderConnections.codexPlan) {
            await SecureCodexAccountStore(
              storage: secure,
              platform: platform,
            ).write(
              CodexAccountSession(
                accessToken: 'e30.eyJleHAiOjQxMDI0NDQ4MDB9.synthetic',
                refreshToken: 'synthetic-refresh',
                accountId: 'synthetic-account',
                refreshedAt: now,
              ),
            );
          } else if (row.id == ProviderConnections.claudePlan) {
            await SecureClaudeAccountStore(
              storage: secure,
              platform: platform,
            ).write(
              ClaudeAccountSession(
                accessToken: 'synthetic-access',
                refreshToken: 'synthetic-refresh',
                accountId: 'synthetic-account',
                expiresAt: now.add(const Duration(days: 1)),
              ),
            );
          } else {
            await SecureProviderCredentialStore(
              storage: secure,
              platform: platform,
            ).writeSecret(
              row.id,
              row.credentialScopeLabel == null
                  ? credential
                  : ScopedReportingCredential(
                    scope: 'workspace-example',
                    secret: credential,
                  ).encode(),
            );
          }
          final reporting = _StubReportingTransport();
          PhoneLiveBindings createLive() {
            final http = ProviderReportingHttp(transport: reporting);
            return PhoneLiveBindings.create(
              secureStorage: secure,
              cachePlatform: platform,
              codexClient: CodexAccountClient(
                transport: _RejectedCodexTransport(),
                clock: () => now,
              ),
              claudeClient: ClaudeAccountClient(
                transport: const _StubClaudeTransport(),
                clock: () => now,
              ),
              openAiClient: OpenAiReportingClient(http: http),
              anthropicClient: AnthropicReportingClient(http: http),
              cursorClient: CursorPlanClient(http: http),
              cursorReportingClient: CursorPlatformClient(http: http),
              openRouterClient: OpenRouterReportingClient(http: http),
            );
          }

          final failures = <Object>[];
          await providerSyncOnce(
            load:
                (owner) => loadProviderSyncWork(owner, createLive: createLive),
            markWidgetStale: ({required isCurrent}) async {},
            logFailure: (_, error, _) => failures.add(error),
          );
          expect(failures, hasLength(1));
          final notices = NativeConnectionRejectionNoticeStore(
            platform: platform,
          );
          final event = (await notices.read()).single;
          expect(event.connection, row.id);
          expect(event.dismissed, isFalse);
          if (credential.startsWith('sk-ant-admin')) expect(reporting.calls, 0);
          final live = createLive();
          if (row.id == ProviderConnections.codexPlan) {
            expect(await live.codexAccountService.isConnected(), isFalse);
          } else if (row.id == ProviderConnections.claudePlan) {
            expect(await live.claudeAccountService.isConnected(), isFalse);
          } else {
            expect(await live.credentialStore.readSecret(row.id), isNotNull);
          }
          if (row.id == ProviderConnections.cursorPlan) {
            expect(
              (failures.single as DashboardLoadException).reportingOutcomes,
              isEmpty,
            );
          }
          final observed = <ConnectionReportingUpdate>[];
          if (row.id == ProviderConnections.codexPlan ||
              row.id == ProviderConnections.claudePlan) {
            expect(
              (await live.repository.loadObserved(observed.add)).accounts,
              isEmpty,
            );
          } else {
            await expectLater(
              live.repository.loadObserved(observed.add),
              throwsA(isA<DashboardLoadException>()),
            );
          }
          expect(
            observed.where(
              (update) => update.connection == ProviderConnections.cursorPlan,
            ),
            isEmpty,
          );
          await bridge.invoke('test', 'restart', {});
          expect(
            (await NativeConnectionRejectionNoticeStore(
                  platform: bridge.platform('cold'),
                ).read())
                .single
                .eventId,
            event.eventId,
          );
        },
      );
    }

    test(
      'headless retains the wallet cache and replaces a retired widget reading',
      () async {
        const source = ProviderConnections.deepSeekPlatform;
        const cursor = ProviderConnections.cursorPlan;
        final platform = bridge.platform('wallet-cache');
        final transport = _StubReportingTransport();
        var cursorRequests = 0;
        final live = PhoneLiveBindings.create(
          secureStorage: FakeSecureStorage(),
          cachePlatform: platform,
          cursorClient: CursorPlanClient(
            http: ProviderReportingHttp(
              transport: _CursorPlanTransport(
                40,
                onRequest: () => cursorRequests++,
              ),
            ),
          ),
          deepSeekWalletClient: DeepSeekWalletClient(
            http: ProviderReportingHttp(transport: transport),
          ),
        );
        final store = live.credentialStore as SecureProviderCredentialStore;
        await store.writeSecret(source, 'synthetic-wallet-key');
        final version = (await store.readVersion(source))!;
        final snapshot = DashboardSnapshot.fromJsonString(
          File(
            '../../fixtures/snapshots/dashboard_deepseek.json',
          ).readAsStringSync(),
        );
        final cache = ConnectionSnapshotCache(
          connection: source.storageKey,
          platform: platform,
          readCredentialVersion: () => store.readVersion(source),
        );
        expect(await cache.store(snapshot, version), isTrue);

        await store.writeSecret(cursor, 'synthetic-cursor-session');
        await SecurePhoneWidgetPreferenceStore().write(
          const PhoneWidgetPreferences(selectedIds: [cursorOwnPoolId]),
        );
        final capture = _SurfaceCapture();
        final replies = <String, Object?>{
          'beginLoad': {
            'load': 1,
            'settingsRevision': 0,
            'observed': 0,
            'established': false,
          },
          'accept': true,
          'established': false,
          'issue': 1,
        };
        _bindSurfaces(capture: capture, replies: replies);
        final failures = <String>[];
        late AutomaticPollContext poll;
        Future<void> run() => providerSyncOnce(
          load: (owner) {
            poll = AutomaticPollContext.current!;
            return loadProviderSyncWork(
              owner,
              createLive: () => live,
              readWindows: (_) => const [],
            );
          },
          markWidgetStale: ({required isCurrent}) async {},
          logFailure: (step, _, _) => failures.add(step),
        );
        await run();
        expect(failures, isEmpty);
        expect(cursorRequests, 1);
        expect(capture.widgetData['row_count'], 1);
        expect(capture.widgetData['row_0_percent'], '60% left');
        expect(capture.redraws, hasLength(1));

        await store.deleteSecret(cursor);
        replies.addAll({
          'beginLoad': {
            'load': 2,
            'settingsRevision': 0,
            'observed': 1,
            'established': true,
          },
          'established': true,
          'issue': 2,
        });
        await run();
        expect(failures, isEmpty);
        expect(cursorRequests, 1);
        expect(capture.redraws, hasLength(2));
        expect(capture.widgetData['ticket'], 2);
        expect(capture.widgetData['row_count'], 0);
        expect(capture.widgetData['empty'], '1');
        expect(capture.widgetData['row_0_percent'], isEmpty);
        expect(
          poll.skipped[source.storageKey],
          isA<ForegroundReportNotRequested>(),
        );
        expect(poll.retainedAccountIds[source.storageKey], {
          snapshot.accounts.single.accountId,
        });
        expect(transport.calls, 0);
        expect(await live.rejectionNotices.read(), isEmpty);
        expect((await store.readVersion(source))!.sameCache(version), isTrue);
      },
    );

    test(
      'paused bindings omit Claude plan during offline fallback and recovery',
      () async {
        const plan = ProviderConnections.claudePlan;
        const organization = ProviderConnections.anthropicPlatform;
        const paste = 'wardpulse.anthropic.plan.secret';
        final secure = FakeSecureStorage();
        final now = DateTime.utc(2026, 11, 21, 12);
        final platform = bridge.platform('seed');
        await bridge.invoke('test', 'setClock', {
          'value': now.millisecondsSinceEpoch,
        });
        final store = SecureClaudeAccountStore(
          storage: secure,
          platform: platform,
        );
        await store.write(
          ClaudeAccountSession(
            accessToken: 'fake-expired',
            refreshToken: 'fake-refresh',
            accountId: 'fake-upgrade-account',
            expiresAt: now,
          ),
        );
        final secrets = SecureProviderCredentialStore(
          storage: secure,
          platform: platform,
        );
        await secrets.writeSecret(organization, 'fake-console-reporting-key');
        await secrets.writeSecret(
          ProviderConnections.cursorPlan,
          'fake-cursor-session',
        );
        final personalRequests = <String>[];
        var organizationRequests = 0;
        var cursorRequests = 0;
        PhoneLiveBindings create(
          String owner, {
          required bool paused,
          bool cursorOffline = false,
        }) => PhoneLiveBindings.create(
          claudePlanPaused: paused,
          secureStorage: secure,
          cachePlatform: bridge.platform(owner),
          claudeClient: ClaudeAccountClient(
            clock: () => now,
            transport: _UpgradeClaudeTransport(personalRequests),
          ),
          anthropicClient: AnthropicReportingClient(
            http: ProviderReportingHttp(
              transport: _OpenAiReportingTransport(
                providerFails: false,
                onRequest: () => organizationRequests++,
              ),
            ),
          ),
          cursorClient: CursorPlanClient(
            http: ProviderReportingHttp(
              transport: _CursorPlanTransport(
                40,
                offline: cursorOffline,
                onRequest: () => cursorRequests++,
              ),
            ),
          ),
        );

        final debug = create('debug', paused: false);
        final debugSnapshot = await debug.repository.load();
        expect(
          debugSnapshot.accounts.map((account) => account.connection),
          containsAll([
            plan.storageKey,
            organization.storageKey,
            'cursor.plan',
          ]),
        );
        expect(personalRequests, [
          'POST /v1/oauth/token',
          'GET /api/oauth/usage',
        ]);
        const rules = AlertThresholdPreferences(
          connections: {
            'anthropic.plan': ConnectionAlertThresholds(
              plan: AlertPercentThreshold(at: 30),
            ),
          },
        );
        expect(applyUserAlertSettings(debugSnapshot, rules).alerts, isNotEmpty);
        await SecureAlertThresholdPreferenceStore().write(rules);
        final planAccount = debugSnapshot.accounts.singleWhere(
          (account) => account.connection == plan.storageKey,
        );
        final historyOwner = planAccount.historyOwner!;
        final window = planAccount.allowances.singleWhere(
          (allowance) => allowance.id == 'claude-five-hour',
        );
        final key = (
          accountId: planAccount.accountId,
          historyOwner: historyOwner,
          allowanceId: window.id,
        );
        final history = SecureRecoveryWatchlistStore();
        await history.writeObserved(
          [key],
          {historyOwner},
          requirements: {key: window.recoveryRequirements!},
        );
        await SecureRecoveryNotificationPreferenceStore().write(true);
        final saved = await history.readPendingOwners({historyOwner});
        final recoverable =
            reconcilePlanRecoveries(
              debugSnapshot,
              saved.pending,
            ).recoveries.single;
        expect(recoverable.allowanceId, key.allowanceId);
        expect(recoverable.historyOwner, historyOwner);

        final expired = (await store.readVersioned())!;
        await store.refresh(
          ClaudeAccountSession(
            accessToken: expired.value.accessToken,
            refreshToken: expired.value.refreshToken,
            accountId: expired.value.accountId,
            expiresAt: now,
          ),
          expired.version,
        );
        secure.values[paste] = 'fake-old-paste';
        final version = (await store.readVersioned())!.version;
        expect(
          await platform.invoke('readSnapshot', {
            'connection': plan.storageKey,
            'expected': version.values,
          }),
          isNotNull,
        );
        for (final (field, value) in [
          ('rejectionEvent', version.values['committedConnection']),
          ('rejectionDismissed', 'false'),
        ]) {
          await bridge.invoke('test', 'setDisk', {
            'key': '${plan.storageKey}.$field',
            'value': value,
          });
        }
        expect((await debug.rejectionNotices.read()).single.connection, plan);

        personalRequests.clear();
        final foreground = create('foreground', paused: true);
        // Admission stays closed even before startup retirement reaches storage.
        final foregroundSnapshot = await foreground.repository.load();
        expect(
          foregroundSnapshot.accounts.map((account) => account.connection),
          unorderedEquals([organization.storageKey, 'cursor.plan']),
        );
        expect(
          foregroundSnapshot.connectionVersions,
          isNot(contains(plan.storageKey)),
        );
        expect(await foreground.rejectionNotices.read(), isEmpty);
        expect(await foreground.claudeAccountService.isConnected(), isFalse);
        expect(
          foreground.claudeAccountService.startLogin,
          throwsA(isA<ClaudeAccountException>()),
        );
        expect(await foreground.claudeAccountService.fetchReport(), isNull);
        await foreground.claudeAccountService.disconnect();
        expect(personalRequests, isEmpty);

        final notificationPlatform = FlutterLocalNotificationsPlatform.instance;
        final targetPlatform = debugDefaultTargetPlatformOverride;
        const channel = MethodChannel(
          'dexterous.com/flutter/local_notifications',
        );
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        final posted = <int>[];
        addTearDown(() {
          try {
            messenger.setMockMethodCallHandler(channel, null);
            channel.setMethodCallHandler(null);
          } finally {
            FlutterLocalNotificationsPlatform.instance = notificationPlatform;
            debugDefaultTargetPlatformOverride = targetPlatform;
          }
        });
        AndroidFlutterLocalNotificationsPlugin.registerWith();
        debugDefaultTargetPlatformOverride = TargetPlatform.android;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'show')
            posted.add((call.arguments as Map)['id'] as int);
          return true;
        });
        await LocalRecoveryNotifier().notify(recoverable);
        expect(posted, [recoveryNotificationId(recoverable)]);
        posted.clear();

        final capture = _SurfaceCapture();
        _bindSurfaces(capture: capture);
        final failures = <Object>[];
        final organizationBeforeHeadless = organizationRequests;
        final cursorBeforeHeadless = cursorRequests;
        secure.failDeleteKey = paste;
        expect(
          await runHeadlessProviderTask(
            HeadlessProviderSync.taskName,
            sync:
                () => providerSyncOnce(
                  load:
                      (owner) => loadProviderSyncWork(
                        owner,
                        createLive:
                            () => create(
                              'headless',
                              paused: true,
                              cursorOffline: true,
                            ),
                        watchRingStore: _WatchRead(
                          () async => const WatchRingPreferences(
                            selectedIds: [claudePlanRingId, cursorOwnPoolId],
                          ),
                        ),
                        widgetStore: _WidgetRead(
                          () async => const PhoneWidgetPreferences(
                            selectedIds: [_ordinaryWidgetId, cursorOwnPoolId],
                          ),
                        ),
                      ),
                  logFailure: (_, error, _) => failures.add(error),
                ),
          ),
          isTrue,
        );
        expect(failures, isEmpty);
        expect(personalRequests, isEmpty);
        expect(organizationRequests, greaterThan(organizationBeforeHeadless));
        expect(cursorRequests, cursorBeforeHeadless + 1);
        expect(secure.values[paste], 'fake-old-paste');
        expect(
          await platform.invoke('readSnapshot', {
            'connection': plan.storageKey,
            'expected': version.values,
          }),
          isNull,
        );
        expect(_watchUsage(capture.watchSummaries.single), {
          cursorOwnPoolId: 40,
        });
        expect(capture.watchSummaries.single['alerts'], isEmpty);
        expect(capture.watchSummaries.single['isStale'], isTrue);
        expect(
          (capture.watchSummaries.single['allowances'] as List).map(
            (allowance) => (allowance as Map)['label'],
          ),
          everyElement(startsWith('Cursor · ')),
        );
        expect(posted, isEmpty);
        expect((await history.readOwners({historyOwner})).keys, [key]);
        expect(capture.redraws.single, containsPair('row_count', 1));
        expect(capture.redraws.single, containsPair('row_0_family', 'Cursor'));
        expect(
          capture.redraws.single,
          containsPair('row_0_percent', '60% left'),
        );
        expect(capture.redraws.single, containsPair('stale', '1'));
        expect(
          await secrets.readSecret(organization),
          'fake-console-reporting-key',
        );
      },
    );

    test(
      'headless Claude rejection retires after the replacement stores a live report',
      () async {
        const id = ProviderConnections.claudePlan;
        final secure = FakeSecureStorage();
        final now = DateTime.utc(2026, 11, 21, 12);
        final store = SecureClaudeAccountStore(
          storage: secure,
          platform: bridge.platform('ui'),
        );
        ClaudeAccountSession session(String token) => ClaudeAccountSession(
          accessToken: token,
          refreshToken: 'synthetic-refresh',
          accountId: 'synthetic-account',
          expiresAt: now.add(const Duration(days: 1)),
        );
        PhoneLiveBindings createLive(
          ConnectionCachePlatform platform,
          ClaudeHttpResponse response,
        ) => PhoneLiveBindings.create(
          secureStorage: secure,
          cachePlatform: platform,
          claudeClient: ClaudeAccountClient(
            transport: _StubClaudeTransport(response),
            clock: () => now,
          ),
        );

        await bridge.invoke('test', 'setClock', {
          'value': now.millisecondsSinceEpoch,
        });
        await store.write(session('synthetic-rejected'));
        final headless = createLive(
          bridge.platform('headless'),
          const ClaudeHttpResponse(statusCode: 401, body: '{}'),
        );
        final failures = <Object>[];
        await providerSyncOnce(
          load:
              (owner) =>
                  loadProviderSyncWork(owner, createLive: () => headless),
          markWidgetStale: ({required isCurrent}) async {},
          logFailure: (_, error, _) => failures.add(error),
        );
        final event = (await headless.rejectionNotices.read()).single;
        expect(event.connection, id);
        expect(event.dismissed, isFalse);
        expect((failures.single as DashboardLoadException).syncRejection, (
          connection: id.storageKey,
          eventId: event.eventId,
        ));
        expect(await store.read(), isNull);

        await store.write(session('synthetic-replacement'));
        final replacement = (await store.readVersioned())!.version;
        expect(replacement.values['committedConnection'], isA<String>());
        expect(replacement.values['committedConnection'], isNot(event.eventId));
        final unavailable = createLive(
          bridge.platform('foreground'),
          const ClaudeHttpResponse(statusCode: 503, body: '{}'),
        );
        final notices = unavailable.rejectionNotices;
        final afterReconnect = (await notices.read()).single;
        expect(afterReconnect.eventId, event.eventId);
        expect(afterReconnect.dismissed, isFalse);
        await expectLater(
          unavailable.repository.load(),
          throwsA(
            isA<DashboardLoadException>().having(
              (error) => error.issue,
              'issue',
              DashboardSyncIssue.claudeUnavailable,
            ),
          ),
        );
        expect((await notices.read()).single.dismissed, isFalse);

        final platform = ObservingCachePlatform(bridge.platform('foreground'));
        String? stamp;
        Object? write;
        platform.onComplete = (method, arguments, result) {
          if (method != 'writeSnapshot' ||
              arguments['connection'] != id.storageKey) {
            return;
          }
          stamp = arguments['stamp'] as String?;
          write = result;
        };
        final live = createLive(
          platform,
          const ClaudeHttpResponse(
            statusCode: 200,
            body: '{"five_hour":{"utilization":42}}',
          ),
        );
        final snapshot = await live.repository.load();
        expect(snapshot.accounts.single.connection, id.storageKey);
        expect(snapshot.accounts.single.allowances.single.usedPercent, 42);
        expect(stamp, isNotEmpty);
        expect(write, containsPair('status', 'stored'));

        await bridge.invoke('test', 'restart', {});
        final cold = bridge.platform('cold');
        final encoded = await cold.invoke('readSnapshot', {
          'connection': id.storageKey,
          'expected': replacement.values,
        });
        final cached = DashboardSnapshot.fromJsonString(encoded as String);
        expect(cached.accounts.single.allowances.single.usedPercent, 42);
        final coldNotices = NativeConnectionRejectionNoticeStore(
          platform: cold,
        );
        final recovered = (await coldNotices.read()).single;
        expect(recovered.eventId, event.eventId);
        expect(
          recovered.dismissed,
          isTrue,
          reason: 'The stored report retires the earlier warning.',
        );
      },
    );
  });

  test(
    'headless validates ownership immediately before each surface',
    () async {
      final attempts = <String>[];
      var current = true;
      await providerSyncOnce(
        load:
            (_) async => ProviderSyncWork(
              isCurrent: () async => current,
              syncWatch: () async {
                attempts.add('watch');
                current = false;
              },
              syncWidget: () async {
                attempts.add('widget');
              },
              syncRecoveries: () async {
                attempts.add('recovery');
              },
              syncAlerts: () async {
                attempts.add('alerts');
              },
            ),
      );
      expect(attempts, ['watch']);
    },
  );
  test(
    'retired headless snapshot cannot reach any surface or recovery',
    () async {
      final attempts = <String>[];
      await providerSyncOnce(
        load:
            (_) async => ProviderSyncWork(
              isCurrent: () async => false,
              syncWatch: () async {
                attempts.add('watch');
              },
              syncWidget: () async {
                attempts.add('widget');
              },
              syncRecoveries: () async {
                attempts.add('recovery');
              },
              syncAlerts: () async {
                attempts.add('alerts');
              },
            ),
      );
      expect(attempts, isEmpty);
    },
  );

  test('missing watch plugin does not skip widget or recovery work', () async {
    final attempts = <String>[];
    final failures = <_RecordedFailure>[];
    final snapshot = DashboardSnapshot.empty(
      generatedAt: DateTime.utc(2026, 10, 4),
    );

    await providerSyncOnce(
      load:
          (_) async => ProviderSyncWork(
            syncWatch: () async {
              attempts.add('watch');
              // No mock handler: this is the real headless failure mode that used
              // to stop the tick at the activity-owned channel.
              await const MethodChannelWatchSyncService().sync(
                snapshot,
                const WatchRingPreferences(),
              );
            },
            syncWidget: () async {
              attempts.add('widget');
            },
            syncRecoveries: () async {
              attempts.add('recovery');
            },
            syncAlerts: () async {
              attempts.add('alerts');
            },
          ),
      logFailure: (step, error, stackTrace) {
        failures.add((step: step, error: error, stackTrace: stackTrace));
      },
    );

    expect(attempts, ['watch', 'widget', 'recovery', 'alerts']);
    expect(failures, hasLength(1));
    expect(failures.single.step, 'watch');
    expect(failures.single.error, isA<MissingPluginException>());
    expect(failures.single.stackTrace.toString(), isNotEmpty);
  });

  for (final failedStep in ['watch', 'widget', 'recovery', 'alerts']) {
    test(
      '$failedStep failure leaves every step attempted exactly once',
      () async {
        final attempts = {'watch': 0, 'widget': 0, 'recovery': 0, 'alerts': 0};
        final failures = <_RecordedFailure>[];

        Future<void> attempt(String step) async {
          attempts[step] = attempts[step]! + 1;
          if (step == failedStep) {
            throw StateError('$step unavailable');
          }
        }

        await providerSyncOnce(
          load:
              (_) async => ProviderSyncWork(
                syncWatch: () => attempt('watch'),
                syncWidget: () => attempt('widget'),
                syncRecoveries: () => attempt('recovery'),
                syncAlerts: () => attempt('alerts'),
              ),
          logFailure: (step, error, stackTrace) {
            failures.add((step: step, error: error, stackTrace: stackTrace));
          },
        );

        expect(attempts, {'watch': 1, 'widget': 1, 'recovery': 1, 'alerts': 1});
        expect(failures, hasLength(1));
        expect(failures.single.step, failedStep);
        expect(failures.single.error, isA<StateError>());
        expect(failures.single.stackTrace.toString(), isNotEmpty);
      },
    );
  }

  test('setup failure is logged while the recognized task succeeds', () async {
    final failures = <_RecordedFailure>[];

    final succeeded = await runHeadlessProviderTask(
      HeadlessProviderSync.taskName,
      sync:
          () => providerSyncOnce(
            load: (_) async => throw StateError('credentials unavailable'),
            markWidgetStale: ({required isCurrent}) async {},
            logFailure: (step, error, stackTrace) {
              failures.add((step: step, error: error, stackTrace: stackTrace));
            },
          ),
    );

    expect(succeeded, isTrue);
    expect(failures, hasLength(1));
    expect(failures.single.step, 'setup');
    expect(failures.single.error, isA<StateError>());
    expect(failures.single.stackTrace.toString(), isNotEmpty);
  });

  test(
    'provider load failure marks retained widget rows stale and redraws',
    () async {
      final data = <String, Object?>{
        'row_count': 1,
        'empty': '0',
        'stale': '0',
        'row_0_percent': '46% left',
        'row_0_label': 'Claude plan',
      };
      final original = Map<String, Object?>.from(data);
      final capture = _SurfaceCapture()..widgetData.addAll(data);
      _bindSurfaces(capture: capture);
      final failures = <String>[];
      final succeeded = await runHeadlessProviderTask(
        HeadlessProviderSync.taskName,
        sync:
            () => providerSyncOnce(
              load: (_) async => throw const DashboardLoadException(),
              logFailure: (step, _, _) => failures.add(step),
            ),
      );

      expect(succeeded, isTrue);
      expect(failures, ['setup']);
      expect(capture.widgetData, {...original, 'stale': '1'});
      expect(capture.redraws, hasLength(1));
    },
  );

  test(
    'stale widget delivery failure is logged independently from setup',
    () async {
      final failures = <String>[];
      final succeeded = await runHeadlessProviderTask(
        HeadlessProviderSync.taskName,
        sync:
            () => providerSyncOnce(
              load: (_) async => throw const DashboardLoadException(),
              markWidgetStale: ({required isCurrent}) async {
                throw StateError('Widget unavailable');
              },
              logFailure: (step, _, _) => failures.add(step),
            ),
      );
      expect(succeeded, isTrue);
      expect(failures, ['setup', 'widget']);
    },
  );

  group('headless saved surface choices', () {
    test(
      'headless watch replacement publishes the saved Fable selection',
      () async {
        final snapshot = _surfaceSnapshot();
        final watchStore = SecureWatchRingPreferenceStore();
        const initial = WatchRingPreferences(selectedIds: [claudePlanRingId]);
        const edited = WatchRingPreferences(selectedIds: [claudeFableRingId]);
        expect(
          resolveWatchRings(
            snapshot,
            initial,
          ).map((ring) => (ring.id, ring.usedPercent)),
          [(claudePlanRingId, 40)],
        );
        expect(
          resolveWatchRings(
            snapshot,
            edited,
          ).map((ring) => (ring.id, ring.usedPercent)),
          [(claudeFableRingId, 90)],
        );
        await watchStore.write(initial);
        await SecurePhoneWidgetPreferenceStore().write(_bothWidgetChoices);
        final capture = _SurfaceCapture();
        _bindSurfaces(capture: capture);
        final headless = _HeadlessRun();
        final live = _LiveFixture(snapshot: snapshot);
        final run = runHeadlessProviderTask(
          HeadlessProviderSync.taskName,
          sync: () => headless.sync(live.create),
        );
        addTearDown(() async {
          if (!live.release.isCompleted) live.release.complete();
          await run;
        });
        await live.started.future;
        await watchStore.write(edited);
        live.release.complete();
        expect(await run, isTrue);

        expect(live.loads, 1);
        expect(headless.failures, isEmpty);
        expect(headless.staleWrites, 0);
        expect(capture.watchSummaries, hasLength(1));
        expect(_watchUsage(capture.watchSummaries.single), {
          claudeFableRingId: 90,
        });
        expect(
          capture.watchSummaries.single['creditsGlance'],
          containsPair('text', '1.2K'),
        );
        _expectWidgetRows(capture);
      },
    );

    test(
      'headless explicit empty watch selection suppresses rings and credits',
      () async {
        final snapshot = _surfaceSnapshot();
        final watchStore = SecureWatchRingPreferenceStore();
        const initial = WatchRingPreferences(
          selectedIds: [claudePlanRingId, claudeFableRingId],
        );
        final populated =
            jsonDecode(
                  WatchDashboardSummaryPayload.fromSnapshot(
                    snapshot,
                    initial,
                  ).encode(),
                )
                as Map<String, dynamic>;
        expect(_watchUsage(populated), {
          claudePlanRingId: 40,
          claudeFableRingId: 90,
        });
        expect(populated['creditsGlance'], containsPair('text', '1.2K'));
        await watchStore.write(initial);
        await SecurePhoneWidgetPreferenceStore().write(_bothWidgetChoices);
        final capture = _SurfaceCapture();
        _bindSurfaces(capture: capture);
        final headless = _HeadlessRun();
        final live = _LiveFixture(snapshot: snapshot);
        final run = runHeadlessProviderTask(
          WorkmanagerRecoveryWakeScheduler.taskName,
          sync: () => headless.sync(live.create),
        );
        addTearDown(() async {
          if (!live.release.isCompleted) live.release.complete();
          await run;
        });
        await live.started.future;
        await watchStore.write(const WatchRingPreferences(selectedIds: []));
        live.release.complete();
        expect(await run, isTrue);

        expect(live.loads, 1);
        expect(headless.failures, isEmpty);
        expect(headless.staleWrites, 0);
        expect(capture.watchSummaries, hasLength(1));
        expect(capture.watchSummaries.single['rings'], isEmpty);
        expect(capture.watchSummaries.single['creditsGlance'], isNull);
        _expectWidgetRows(capture);
      },
    );

    test('headless Wear cooldown ignores a newer wallet report', () async {
      final walletAt = DateTime.now().toUtc().subtract(
        const Duration(seconds: 30),
      );
      final planAt = walletAt.subtract(const Duration(hours: 3));
      final plan = freshnessSnapshot([
        freshnessAccount(
          'cursor',
          'cursor.plan',
          at: planAt,
          allowances: [freshnessAllowance('cursor-plan-models')],
        ),
      ], at: planAt);
      final capture = _SurfaceCapture();
      _bindSurfaces(capture: capture);
      final live = _LiveFixture(snapshot: withWalletReport(plan, walletAt));
      live.release.complete();
      final headless = _HeadlessRun();
      await headless.sync(live.create);

      expect(headless.failures, isNot(contains('watch')));
      final published = capture.watchSummaries.single;
      expect(published['generatedAt'], plan.generatedAt.toIso8601String());
      expect(published['manualRefreshAllowed'], isTrue);
      expect(published['manualRefreshAvailableAt'], isNull);
    });

    for (final crossed in [false, true]) {
      test(
        'headless Wear cooldown follows the claim, not a report dated before a clock rollback${crossed ? ' once the clock passes it' : ''}',
        () async {
          final now = DateTime.now().toUtc();
          final claimedAt = now.subtract(const Duration(minutes: 1));
          // The retained report predates the rollback. Once crossed, the clock
          // passed its time between the claim and publication.
          final reportAt =
              crossed
                  ? now.subtract(const Duration(seconds: 30))
                  : now.add(const Duration(hours: 1));
          final snapshot = DashboardSnapshot.fromJson({
            ..._surfaceSnapshot().toJson(),
            'generatedAt': reportAt.toIso8601String(),
          });
          await SecureWatchRingPreferenceStore().write(
            const WatchRingPreferences(selectedIds: [claudePlanRingId]),
          );
          final capture = _SurfaceCapture();
          _bindSurfaces(capture: capture);
          final headless = _HeadlessRun();
          final live = _LiveFixture(snapshot: snapshot)
            ..claims['anthropic.plan'] = (
              at: claimedAt,
              version: CredentialVersion({'generation': 'plan-1'}),
            );
          live.release.complete();
          await headless.sync(live.create);

          expect(headless.failures, isNot(contains('watch')));
          final published = capture.watchSummaries.single;
          // Display keeps the report's own time.
          expect(published['generatedAt'], reportAt.toIso8601String());
          expect(published['manualRefreshAllowed'], isFalse);
          expect(
            published['manualRefreshAvailableAt'],
            claimedAt.add(ManualRefreshWindow.floor).toIso8601String(),
          );
        },
      );
    }

    test(
      'headless Wear cooldown ignores a claim whose credential retired during the poll',
      () async {
        final now = DateTime.now().toUtc();
        final healthyAt = now.subtract(const Duration(minutes: 1));
        final reportAt = now.subtract(const Duration(seconds: 30));
        final snapshot = DashboardSnapshot.fromJson({
          ..._surfaceSnapshot().toJson(),
          'generatedAt': reportAt.toIso8601String(),
        });
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(selectedIds: [claudePlanRingId]),
        );
        final capture = _SurfaceCapture();
        _bindSurfaces(capture: capture);
        final headless = _HeadlessRun();
        final live =
            _LiveFixture(snapshot: snapshot)
              ..claims['anthropic.plan'] = (
                at: healthyAt,
                version: CredentialVersion({'generation': 'plan-1'}),
              )
              // A future claim recorded before its credential was replaced.
              ..claims['anthropic.platform'] = (
                at: now.add(const Duration(hours: 1)),
                version: CredentialVersion({'generation': 'platform-1'}),
              )
              ..retiredGenerations.add('platform-1');
        live.release.complete();
        await headless.sync(live.create);

        expect(headless.failures, isNot(contains('watch')));
        final published = capture.watchSummaries.single;
        expect(published['generatedAt'], reportAt.toIso8601String());
        expect(published['manualRefreshAllowed'], isFalse);
        expect(
          published['manualRefreshAvailableAt'],
          healthyAt.add(ManualRefreshWindow.floor).toIso8601String(),
        );
      },
    );

    test(
      'headless widget removal publishes only the saved Fable row',
      () async {
        final snapshot = _surfaceSnapshot();
        final widgetStore = SecurePhoneWidgetPreferenceStore();
        const edited = PhoneWidgetPreferences(selectedIds: [claudeFableRingId]);
        expect(
          resolvePhoneWidgetMetrics(
            snapshot,
            _bothWidgetChoices,
          ).map((metric) => (metric.id, metric.usedPercent)),
          [(_ordinaryWidgetId, 40), (claudeFableRingId, 90)],
        );
        expect(
          resolvePhoneWidgetMetrics(
            snapshot,
            edited,
          ).map((metric) => (metric.id, metric.usedPercent)),
          [(claudeFableRingId, 90)],
        );
        await widgetStore.write(_bothWidgetChoices);
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(
            selectedIds: [claudePlanRingId, claudeFableRingId],
          ),
        );
        final capture = _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
        _bindSurfaces(capture: capture);
        final headless = _HeadlessRun();
        final live = _LiveFixture(snapshot: snapshot);
        final run = runHeadlessProviderTask(
          HeadlessProviderSync.taskName,
          sync: () => headless.sync(live.create),
        );
        addTearDown(() async {
          if (!live.release.isCompleted) live.release.complete();
          await run;
        });
        await live.started.future;
        await widgetStore.write(edited);
        live.release.complete();
        expect(await run, isTrue);

        expect(live.loads, 1);
        expect(headless.failures, isEmpty);
        expect(headless.staleWrites, 0);
        expect(capture.watchSummaries, hasLength(1));
        final rings = capture.watchSummaries.single['rings'] as List;
        expect(rings, hasLength(1));
        expect(rings.single['id'], claudePlanRingId);
        expect(rings.single['usedPercent'], 40);
        expect(rings.single['split']['id'], claudeFableRingId);
        expect(rings.single['split']['usedPercent'], 90);
        expect(_watchUsage(capture.watchSummaries.single), {
          claudePlanRingId: 40,
          claudeFableRingId: 90,
        });
        _expectWidgetRows(capture, includeOrdinary: false);
      },
    );

    test(
      'Mock observed during the watch selection read retires publication',
      () async {
        final capture = _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
        final calls = _bindSurfaces(capture: capture);
        final reading = Completer<void>();
        final releaseRead = Completer<void>();
        final live = _LiveFixture(snapshot: _surfaceSnapshot())
          ..release.complete();
        final headless = _HeadlessRun();
        final mode = MemoryDataModeAuthority();
        final run = runHeadlessProviderTask(
          HeadlessProviderSync.taskName,
          sync:
              () => headless.sync(
                live.create,
                modeAuthority: mode,
                watchRingStore: _WatchRead(() async {
                  reading.complete();
                  await releaseRead.future;
                  return SecureWatchRingPreferenceStore().read();
                }),
              ),
        );
        addTearDown(() async {
          if (!releaseRead.isCompleted) releaseRead.complete();
          await run;
        });
        await reading.future;
        expect(live.loads, 1);
        expect(calls, isEmpty);
        await mode.switchTo(DataMode.mock);
        releaseRead.complete();
        expect(await run, isTrue);
        expect(calls, isEmpty);
        expect(capture.widgetData, _priorWidgetRows);
        expect(headless.failures, isEmpty);
        expect(headless.staleWrites, 0);
        expect(
          await const FlutterSecureStorage().read(
            key: 'wardpulse.recovery.exhaustedWindows',
          ),
          isNull,
        );
      },
    );

    for (final validationThrows in [false, true]) {
      final fault = validationThrows ? 'throw' : 'rejection';
      test(
        'a transient watch provenance $fault retires the invocation',
        () async {
          await SecureWatchRingPreferenceStore().write(
            const WatchRingPreferences(selectedIds: [claudePlanRingId]),
          );
          await SecurePhoneWidgetPreferenceStore().write(_bothWidgetChoices);
          final capture =
              _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
          final calls = _bindSurfaces(capture: capture);
          final headless = _HeadlessRun();
          var watchRead = false;
          var checksAfterWatchRead = 0;
          var widgetReads = 0;
          final live =
              _LiveFixture(snapshot: _surfaceSnapshot())
                ..validate = (_) {
                  if (!watchRead || ++checksAfterWatchRead > 1) return true;
                  if (validationThrows) {
                    throw StateError('Synthetic watch provenance failure.');
                  }
                  return false;
                }
                ..release.complete();
          await headless.sync(
            live.create,
            watchRingStore: _WatchRead(() async {
              watchRead = true;
              return SecureWatchRingPreferenceStore().read();
            }),
            widgetStore: _WidgetRead(() async {
              widgetReads++;
              return SecurePhoneWidgetPreferenceStore().read();
            }),
          );
          expect(watchRead, isTrue);
          expect(checksAfterWatchRead, 1);
          expect(widgetReads, 0);
          expect(headless.failures, validationThrows ? ['watch'] : isEmpty);
          expect(headless.staleWrites, 0);
          expect(calls, isEmpty);
          expect(capture.widgetData, _priorWidgetRows);

          await headless.sync(live.create);
          expect(live.loads, 2);
          expect(capture.watchSummaries, hasLength(1));
          _expectWidgetRows(capture);
        },
      );
    }

    test(
      'replaced provenance during the widget selection read preserves dispatched watch',
      () async {
        await SecureWatchRingPreferenceStore().write(
          const WatchRingPreferences(
            selectedIds: [claudePlanRingId, claudeFableRingId],
          ),
        );
        final capture = _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
        final calls = _bindSurfaces(capture: capture);
        final reading = Completer<void>();
        final releaseRead = Completer<void>();
        final live = _LiveFixture(snapshot: _surfaceSnapshot())
          ..release.complete();
        final headless = _HeadlessRun();
        final run = runHeadlessProviderTask(
          WorkmanagerRecoveryWakeScheduler.taskName,
          sync:
              () => headless.sync(
                live.create,
                widgetStore: _WidgetRead(() async {
                  reading.complete();
                  await releaseRead.future;
                  return SecurePhoneWidgetPreferenceStore().read();
                }),
              ),
        );
        addTearDown(() async {
          if (!releaseRead.isCompleted) releaseRead.complete();
          await run;
        });
        await reading.future;
        expect(live.loads, 1);
        expect(calls, ['syncWatchSummary']);
        expect(_watchUsage(capture.watchSummaries.single), {
          claudePlanRingId: 40,
          claudeFableRingId: 90,
        });
        live.current = false;
        releaseRead.complete();
        expect(await run, isTrue);
        expect(calls, ['syncWatchSummary']);
        expect(capture.watchSummaries, hasLength(1));
        expect(capture.widgetData, _priorWidgetRows);
        expect(capture.redraws, isEmpty);
        expect(headless.failures, isEmpty);
        expect(headless.staleWrites, 0);
        expect(
          await const FlutterSecureStorage().read(
            key: 'wardpulse.recovery.exhaustedWindows',
          ),
          isNull,
        );
      },
    );

    for (final surface in ['watch', 'widget']) {
      test(
        '$surface selection read failure retains output and publishes its sibling',
        () async {
          await SecureWatchRingPreferenceStore().write(
            const WatchRingPreferences(
              selectedIds: [claudePlanRingId, claudeFableRingId],
            ),
          );
          await SecurePhoneWidgetPreferenceStore().write(_bothWidgetChoices);
          final priorWatch = <String, dynamic>{
            'rings': [
              {'id': claudePlanRingId, 'usedPercent': 20, 'split': null},
            ],
          };
          final capture =
              _SurfaceCapture()
                ..watchSummaries.add(priorWatch)
                ..widgetData.addAll(_priorWidgetRows);
          final calls = _bindSurfaces(capture: capture);
          final live = _LiveFixture(snapshot: _surfaceSnapshot())
            ..release.complete();
          final headless = _HeadlessRun();
          expect(
            await runHeadlessProviderTask(
              HeadlessProviderSync.taskName,
              sync:
                  () => headless.sync(
                    live.create,
                    watchRingStore:
                        surface == 'watch'
                            ? _WatchRead(
                              () async =>
                                  throw StateError('Watch choice unavailable'),
                            )
                            : null,
                    widgetStore:
                        surface == 'widget'
                            ? _WidgetRead(
                              () async =>
                                  throw StateError('Widget choice unavailable'),
                            )
                            : null,
                  ),
            ),
            isTrue,
          );

          expect(live.loads, 1);
          expect(headless.failures, [surface]);
          expect(headless.staleWrites, 0);
          if (surface == 'watch') {
            expect(capture.watchSummaries, [priorWatch]);
            expect(calls, isNot(contains('syncWatchSummary')));
            _expectWidgetRows(capture);
          } else {
            expect(capture.watchSummaries, hasLength(2));
            expect(_watchUsage(capture.watchSummaries.last), {
              claudePlanRingId: 40,
              claudeFableRingId: 90,
            });
            expect(calls, ['syncWatchSummary']);
            expect(capture.widgetData, _priorWidgetRows);
            expect(capture.redraws, isEmpty);
          }
          // A surface failure must still allow recovery bookkeeping to finish.
          expect(
            await const FlutterSecureStorage().read(
              key: 'wardpulse.recovery.exhaustedWindows',
            ),
            '[]',
          );
        },
      );
    }
  });

  group('headless data mode ownership', () {
    for (final task in [
      HeadlessProviderSync.taskName,
      WorkmanagerRecoveryWakeScheduler.taskName,
    ]) {
      for (final mode in [DataMode.mock, DataMode.demo]) {
        test('$task skips Live setup in ${mode.name}', () async {
          final authority = MemoryDataModeAuthority(mode: mode);
          final surfaces = _bindSurfaces();
          final headless = _HeadlessRun();
          final live = _LiveFixture()..release.complete();
          final succeeded = await runHeadlessProviderTask(
            task,
            sync: () => headless.sync(live.create, modeAuthority: authority),
          );
          expect(succeeded, isTrue);
          expect(live.created, 0);
          expect(surfaces, isEmpty);
          expect(headless.failures, isEmpty);
          expect(headless.staleWrites, 0);
        });
      }
    }

    for (final fail in [false, true]) {
      final outcome = fail ? 'failing' : 'successful';
      test('held $outcome Live load crossing a mode ABA is retired', () async {
        final authority = MemoryDataModeAuthority();
        final surfaces = _bindSurfaces();
        final headless = _HeadlessRun();
        final held = _LiveFixture(fail: fail);
        final run = headless.sync(held.create, modeAuthority: authority);
        try {
          await held.started.future;
          await authority.switchTo(DataMode.mock);
          await authority.switchTo(DataMode.live);
        } finally {
          held.release.complete();
          await run;
        }
        expect(surfaces, isEmpty);
        expect(headless.failures, isEmpty);
        expect(headless.staleWrites, 0);

        final next = _LiveFixture(fail: fail)..release.complete();
        await headless.sync(next.create, modeAuthority: authority);
        expect(next.loads, 1);
        if (fail) {
          expect(headless.failures, ['setup']);
          expect(headless.staleWrites, 1);
        } else {
          expect(surfaces, containsAll(['syncWatchSummary', 'updateWidget']));
        }
      });
    }

    test('credentials replaced after a held failure skip STALE', () async {
      final inner = MemoryDataModeAuthority();
      final authority = _ObservedMode(inner);
      final headless = _HeadlessRun();
      final held = _LiveFixture(fail: true);
      authority.beforeCheck = () async {
        if (held.release.isCompleted) held.current = false;
      };
      final run = headless.sync(held.create, modeAuthority: authority);
      await held.started.future;
      held.release.complete();
      await run;
      expect(headless.failures, ['setup']);
      expect(headless.staleWrites, 0);
    });

    for (final replaced in [false, true]) {
      final credentials = replaced ? 'replaced' : 'kept';
      final outcome = replaced ? 'leave rows unmarked' : 'mark rows STALE';
      test('$credentials before STALE $outcome', () async {
        final data = <String, Object?>{
          'row_count': 1,
          'empty': '0',
          'stale': '0',
        };
        final held = _LiveFixture(fail: true)..release.complete();
        final capture = _SurfaceCapture()..widgetData.addAll(data);
        final calls = _bindSurfaces(capture: capture);
        final failures = <String>[];
        await providerSyncOnce(
          load: (owner) => loadProviderSyncWork(owner, createLive: held.create),
          markWidgetStale: ({required isCurrent}) async {
            if (replaced) held.current = false;
            await HomeWidgetPhoneWidgetSyncService.markExistingRowsStale(
              isCurrent: isCurrent,
            );
          },
          logFailure: (step, _, _) => failures.add(step),
        );
        expect(failures, ['setup']);
        expect(capture.widgetData['stale'], replaced ? '0' : '1');
        expect(calls.contains('updateWidget'), !replaced);
      });
    }

    for (final validationThrows in [false, true]) {
      final outcome = validationThrows ? 'unavailable' : 'rejected';
      test('recovery with $outcome proof cannot mark rows STALE', () async {
        final snapshot = _surfaceSnapshot().withStaleStatus(
          syncIssue: DashboardSyncIssue.credentialUnavailable,
        );
        final validationError = StateError('Synthetic validation failure.');
        var checks = 0;
        final live =
            _LiveFixture(snapshot: snapshot)
              ..validate = (_) {
                if (++checks > 1) return true;
                if (validationThrows) throw validationError;
                return false;
              }
              ..release.complete();
        final capture = _SurfaceCapture()..widgetData.addAll(_priorWidgetRows);
        final calls = _bindSurfaces(capture: capture);
        final failures = <(String, Object)>[];
        await providerSyncOnce(
          load: (owner) => loadProviderSyncWork(owner, createLive: live.create),
          logFailure: (step, error, _) => failures.add((step, error)),
        );
        expect(live.loads, 1);
        expect(checks, 1);
        final (step, error) = failures.single;
        expect(step, 'setup');
        if (validationThrows) {
          expect(error, same(validationError));
        } else {
          expect(
            error,
            isA<StateError>().having(
              (error) => error.message,
              'message',
              'Connection changed during refresh.',
            ),
          );
        }
        expect(calls, isEmpty);
        expect(capture.widgetData, _priorWidgetRows);
        expect(capture.redraws, isEmpty);
      });
    }

    test('mode switch between surfaces stops the remaining effects', () async {
      final mode = MemoryDataModeAuthority();
      final authority = _ObservedMode(mode);
      final surfaces = _bindSurfaces();
      authority.beforeCheck = () async {
        if (surfaces.isNotEmpty && mode.state.mode == DataMode.live) {
          await mode.switchTo(DataMode.mock);
        }
      };
      final headless = _HeadlessRun();
      final live = _LiveFixture()..release.complete();
      await headless.sync(live.create, modeAuthority: authority);
      expect(surfaces, ['syncWatchSummary']);
      expect(headless.failures, isEmpty);
      expect(headless.staleWrites, 0);
    });

    // After redraw: step admission, then the reads of preferences and history.
    for (final check in [2, 3]) {
      test('mode switch at recovery check $check stops bookkeeping', () async {
        final mode = MemoryDataModeAuthority();
        final authority = _ObservedMode(mode);
        final surfaces = _bindSurfaces();
        var sinceRedraw = 0;
        authority.beforeCheck = () async {
          if (surfaces.contains('updateWidget') && ++sinceRedraw == check) {
            await mode.switchTo(DataMode.mock);
          }
        };
        final headless = _HeadlessRun();
        final live = _LiveFixture()..release.complete();
        await headless.sync(live.create, modeAuthority: authority);
        expect(surfaces, containsAll(['syncWatchSummary', 'updateWidget']));
        expect(headless.failures, isEmpty);
        final watchlist = await const FlutterSecureStorage().read(
          key: 'wardpulse.recovery.exhaustedWindows',
        );
        expect(watchlist, isNull);
      });
    }
  });
}

typedef _RecordedFailure = ({String step, Object error, StackTrace stackTrace});

final class _RecordingOfflineClient extends Fake implements HttpClient {
  _RecordingOfflineClient(this.requests);

  final List<Uri> requests;

  @override
  Duration? connectionTimeout;

  @override
  Future<HttpClientRequest> getUrl(Uri url) async {
    requests.add(url);
    throw const SocketException('Unexpected headless HTTP request.');
  }

  @override
  Future<HttpClientRequest> postUrl(Uri url) => getUrl(url);
}

final class _OpenAiReportingTransport implements ProviderHttpTransport {
  const _OpenAiReportingTransport({
    required this.providerFails,
    this.onRequest,
  });

  final bool providerFails;
  final void Function()? onRequest;

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    onRequest?.call();
    return providerFails
        ? const ProviderHttpResponse(statusCode: 500, headers: {}, body: '{}')
        : const ProviderHttpResponse(
          statusCode: 200,
          headers: {},
          body: '{"object":"page","data":[],"has_more":false}',
        );
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) => get(uri, headers: headers);
}

final class _CursorPlanTransport implements ProviderHttpTransport {
  const _CursorPlanTransport(
    this.usedPercent, {
    this.onRequest,
    this.offline = false,
  });

  final int usedPercent;
  final void Function()? onRequest;
  final bool offline;

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    onRequest?.call();
    if (offline) throw TimeoutException('Synthetic Cursor offline.');
    return ProviderHttpResponse(
      statusCode: 200,
      headers: const {},
      body: jsonEncode({
        'membershipType': 'pro_plus',
        'individualUsage': {
          'plan': {
            'enabled': true,
            'autoPercentUsed': usedPercent,
            'apiPercentUsed': 20,
          },
        },
      }),
    );
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async => throw StateError('Unexpected synthetic Cursor request.');
}

final class _StubReportingTransport with BufferedReportingTestTransport {
  int calls = 0;
  ProviderHttpResponse response = const ProviderHttpResponse(
    statusCode: 401,
    headers: {},
    body: '{}',
  );
  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    calls++;
    return response;
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) => get(uri, headers: headers);
}

/// Holds the first provider request, then answers with a server error.
final class _HeldFailingTransport implements ProviderHttpTransport {
  final started = Completer<void>();
  final release = Completer<void>();

  @override
  Future<ProviderHttpResponse> get(
    Uri uri, {
    required Map<String, String> headers,
  }) async {
    if (!started.isCompleted) started.complete();
    await release.future;
    return const ProviderHttpResponse(statusCode: 500, headers: {}, body: '{}');
  }

  @override
  Future<ProviderHttpResponse> post(
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) => get(uri, headers: headers);
}

final class _RejectedCodexTransport implements CodexHttpTransport {
  @override
  Future<CodexHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
  }) async => const CodexHttpResponse(statusCode: 401, body: '{}');
}

final class _StubClaudeTransport implements ClaudeHttpTransport {
  const _StubClaudeTransport([
    this.response = const ClaudeHttpResponse(statusCode: 401, body: '{}'),
  ]);

  final ClaudeHttpResponse response;

  @override
  Future<ClaudeHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
    Duration? timeout,
  }) async => response;
}

final class _UpgradeClaudeTransport implements ClaudeHttpTransport {
  const _UpgradeClaudeTransport(this.requests);

  final List<String> requests;

  @override
  Future<ClaudeHttpResponse> send(
    String method,
    Uri uri, {
    required Map<String, String> headers,
    String? body,
    Duration? timeout,
  }) async {
    requests.add('$method ${uri.path}');
    return switch (method) {
      'POST' => const ClaudeHttpResponse(
        statusCode: 200,
        body:
            '{"access_token":"fake-renewed","refresh_token":"fake-rotated","expires_in":3600}',
      ),
      'GET' => const ClaudeHttpResponse(
        statusCode: 200,
        body: '{"five_hour":{"utilization":42},"seven_day":{"utilization":38}}',
      ),
      _ => throw StateError('Unexpected test request.'),
    };
  }
}

final class _ObservedRepository extends DashboardRepository {
  const _ObservedRepository(this._delegate, this._observer);

  final DashboardRepository _delegate;
  final ReportingObserver _observer;

  @override
  Future<DashboardSnapshot> load() => _delegate.loadObserved(_observer);

  @override
  Future<bool> isSnapshotCurrent(DashboardSnapshot snapshot) =>
      _delegate.isSnapshotCurrent(snapshot);
}

/// One headless run through the production loader, recording its effects.
final class _HeadlessRun {
  final failures = <String>[];
  var staleWrites = 0;

  Future<void> sync(
    PhoneLiveBindings Function() createLive, {
    DataModeAuthority? modeAuthority,
    WatchRingPreferenceStore? watchRingStore,
    PhoneWidgetPreferenceStore? widgetStore,
  }) {
    return providerSyncOnce(
      load:
          (owner) => loadProviderSyncWork(
            owner,
            createLive: createLive,
            watchRingStore: watchRingStore,
            widgetStore: widgetStore,
            // Neither empty nor 40%/90% fixture snapshots have spent windows.
            readWindows: (_) => const [],
          ),
      logFailure: (step, _, _) => failures.add(step),
      markWidgetStale: ({required isCurrent}) async {
        staleWrites++;
      },
      modeAuthority: modeAuthority,
    );
  }
}

final class _ObservedMode implements DataModeAuthority {
  _ObservedMode(this.inner);

  final MemoryDataModeAuthority inner;
  Future<void> Function()? beforeCheck;

  @override
  Future<DataModeOperation> begin({
    bool cacheOnly = false,
    bool waitForSwitch = false,
  }) async {
    final operation = await inner.begin(
      cacheOnly: cacheOnly,
      waitForSwitch: waitForSwitch,
    );
    return DataModeOperation(
      authority: this,
      state: operation.state,
      requestId: operation.requestId,
      cacheOnly: cacheOnly,
    );
  }

  @override
  Future<bool> isCurrent(int generation) async {
    await beforeCheck?.call();
    return inner.isCurrent(generation);
  }

  @override
  Future<DataModeState> read() => inner.read();

  @override
  Future<String?> enter(int generation, {bool settlement = false}) =>
      inner.enter(generation, settlement: settlement);

  @override
  Future<void> exit(String lease, {bool unresolved = false}) =>
      inner.exit(lease, unresolved: unresolved);

  @override
  Future<DataModeSwitch> switchTo(DataMode mode) => inner.switchTo(mode);
}

void _unexpectedFailure(String step, Object error, StackTrace stackTrace) =>
    fail('Unexpected $step failure: $error');

Future<void> providerSyncOnce({
  required ProviderSyncWorkLoader load,
  ProviderSyncFailureLogger logFailure = _unexpectedFailure,
  ProviderSyncStaleMarker markWidgetStale =
      HomeWidgetPhoneWidgetSyncService.markExistingRowsStale,
  DataModeAuthority? modeAuthority,
}) => worker.providerSyncOnce(
  load: load,
  logFailure: logFailure,
  markWidgetStale: markWidgetStale,
  modeAuthority: modeAuthority ?? MemoryDataModeAuthority(),
);

/// The fetch's final validation; its admission check precedes the credential
/// read under a data-mode operation.
bool _isFinalFetchCheck(String method, Map<String, Object?> arguments) =>
    method == 'validFetch' && arguments['forAdmission'] != true;

/// Production bindings whose one repository load can be held or failed.
final class _LiveFixture {
  _LiveFixture({this.fail = false, this.snapshot});

  final bool fail;
  final DashboardSnapshot? snapshot;
  final started = Completer<void>();
  final release = Completer<void>();
  var created = 0;
  var loads = 0;

  /// Repository provenance; `false` models replaced credentials.
  var current = true;
  bool Function(DashboardSnapshot)? validate;

  /// Corrected native anchors admitted claims report for this load, with
  /// each claiming credential.
  final claims = <String, ({DateTime at, CredentialVersion version})>{};

  /// Credential generations retired while the load runs.
  final retiredGenerations = <String>{};

  PhoneLiveBindings create() {
    created++;
    final live = PhoneLiveBindings.create(secureStorage: FakeSecureStorage());
    return PhoneLiveBindings(
      credentialStore: live.credentialStore,
      codexAccountService: live.codexAccountService,
      claudeAccountService: live.claudeAccountService,
      repository: _HeldRepository(this),
    );
  }
}

final class _HeldRepository extends DashboardRepository {
  _HeldRepository(this._fixture);

  final _LiveFixture _fixture;

  @override
  Future<DashboardSnapshot> load() async {
    _fixture.loads++;
    final poll = AutomaticPollContext.current;
    for (final MapEntry(key: connection, value: claim)
        in _fixture.claims.entries) {
      poll?.automaticAt[connection] = claim.at;
      poll?.admittedVersions[connection] = claim.version;
    }
    if (!_fixture.started.isCompleted) _fixture.started.complete();
    await _fixture.release.future;
    if (_fixture.fail) throw const DashboardLoadException();
    return _fixture.snapshot ?? DashboardSnapshot.empty();
  }

  @override
  Future<bool> isSnapshotCurrent(DashboardSnapshot snapshot) async =>
      _fixture.validate?.call(snapshot) ?? _fixture.current;

  @override
  Future<bool> ownsAutomaticCadence(
    String connection,
    CredentialVersion version,
  ) async =>
      !_fixture.retiredGenerations.contains(version.values['generation']);
}

/// Records watch and widget plugin calls; both succeed.
/// Launcher ordering replies; a method without one has no native authority.
const _orderingMethods = {
  'beginLoad',
  'accept',
  'established',
  'issue',
  'beginSettingsWrite',
  'finishSettingsWrite',
  'watchSummaryEstablished',
};

List<String> _bindSurfaces({
  _SurfaceCapture? capture,
  Map<String, Object?> replies = const {},
}) {
  final output = capture ?? _SurfaceCapture();
  final calls = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const channels = [
    MethodChannel('app.wardpulse/watch_sync'),
    MethodChannel('home_widget'),
    MethodChannel('app.wardpulse/widget_publication'),
  ];
  for (final channel in channels) {
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (!replies.containsKey(call.method) &&
          _orderingMethods.contains(call.method)) {
        throw MissingPluginException();
      }
      calls.add(call.method);
      if (replies.containsKey(call.method)) return replies[call.method];
      if (call.method == 'syncWatchSummary') {
        output.watchSummaries.add(
          jsonDecode((call.arguments as Map)['payload'] as String)
              as Map<String, dynamic>,
        );
        output.watchSelections.add(
          (call.arguments as Map)['selection'] as Map<Object?, Object?>?,
        );
        return null;
      }
      switch (call.method) {
        case 'publish':
          output.widgetData.addAll(
            Map<String, Object?>.from(call.arguments as Map)
              ..remove('generation'),
          );
          return true;
        case 'markStale':
          if ((output.widgetData['row_count'] as int? ?? 0) <= 0 ||
              output.widgetData['empty'] == '1') {
            return null;
          }
          output.widgetData['stale'] = '1';
          return true;
        case 'updateWidget':
          output.redraws.add(Map.of(output.widgetData));
          return true;
        default:
          throw MissingPluginException();
      }
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
  }
  return calls;
}

final class _SurfaceCapture {
  final watchSummaries = <Map<String, dynamic>>[];

  /// The selection proof Android checks with each watch send claim.
  final watchSelections = <Map<Object?, Object?>?>[];
  final widgetData = <String, Object?>{};
  final redraws = <Map<String, Object?>>[];
}

const _ordinaryWidgetId = 'allowance.claude.claude-five-hour';
const _bothWidgetChoices = PhoneWidgetPreferences(
  selectedIds: [_ordinaryWidgetId, claudeFableRingId],
);
const _priorWidgetRows = <String, Object?>{
  'row_count': 2,
  'empty': '0',
  'stale': '0',
  'row_0_kind': 'allowance',
  'row_0_family': 'Claude',
  'row_0_pool': 'Fable weekly',
  'row_0_label': 'Claude · Fable',
  'row_0_percent': '30% left',
  'row_1_kind': 'allowance',
  'row_1_family': 'Claude',
  'row_1_pool': '5h',
  'row_1_label': 'Claude · 5h',
  'row_1_percent': '80% left',
};

Map<String, num> _watchUsage(Map<String, dynamic> summary) {
  final usage = <String, num>{};
  for (final ring in summary['rings'] as List) {
    usage[ring['id'] as String] = ring['usedPercent'] as num;
    final split = ring['split'];
    if (split != null)
      usage[split['id'] as String] = split['usedPercent'] as num;
  }
  return usage;
}

void _expectWidgetRows(_SurfaceCapture capture, {bool includeOrdinary = true}) {
  final rows = [
    ('Fable weekly', 'Claude · Fable', '10% left'),
    if (includeOrdinary) ('5h', 'Claude · 5h', '60% left'),
  ];
  final data = capture.widgetData;
  expect(data['row_count'], rows.length);
  expect(data['stale'], '0');
  expect(data['empty'], '0');
  for (final (i, (pool, label, percent)) in rows.indexed) {
    expect(data['row_${i}_kind'], 'allowance');
    expect(data['row_${i}_family'], 'Claude');
    expect(data['row_${i}_pool'], pool);
    expect(data['row_${i}_label'], label);
    expect(data['row_${i}_percent'], percent);
  }
  for (var i = rows.length; i < phoneWidgetSlotCount; i++) {
    final cleared = data.entries.where(
      (entry) => entry.key.startsWith('row_${i}_'),
    );
    expect(cleared, isNotEmpty);
    expect(cleared.map((entry) => entry.value), everyElement(''));
  }
  expect(capture.redraws, hasLength(1));
  expect(capture.redraws.single, data);
}

DashboardSnapshot _surfaceSnapshot() {
  final base =
      DashboardSnapshot.empty(generatedAt: DateTime.utc(2026, 11, 9)).toJson();
  return DashboardSnapshot.fromJson({
    ...base,
    'accounts': [
      {
        'accountId': 'claude-local',
        'provider': 'claude',
        'connection': ProviderConnections.claudePlan.storageKey,
        'status': 'ok',
        'today': base['todayTotal'],
        'week': base['weekTotal'],
        'month': base['monthTotal'],
        'credits': <Object?>[],
        'buckets': <Object?>[],
        'modelBreakdown': <Object?>[],
        'lastSuccessfulSyncAt': '2026-11-09T00:00:00Z',
        'allowances': [
          for (final (id, label, usedPercent, windowMinutes) in [
            ('claude-five-hour', '5h', 40.0, 300),
            ('claude-seven-day-fable', 'Fable weekly', 90.0, 10080),
          ])
            {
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
            },
          {
            'id': 'claude-extra-usage',
            'source': 'purchased',
            'label': 'Extra usage',
            'usedPercent': null,
            'used': null,
            'limit': null,
            'remaining': {'value': '1200', 'unit': 'credits'},
            'unlimited': false,
            'windowMinutes': null,
            'resetsAt': null,
            'status': 'ok',
          },
        ],
      },
    ],
  });
}

final class _WatchRead implements WatchRingPreferenceStore {
  _WatchRead(this.load);

  final Future<WatchRingPreferences> Function() load;

  @override
  Future<WatchRingPreferences> read() => load();

  @override
  Future<void> write(WatchRingPreferences value) =>
      throw UnsupportedError('Read-only test store.');
}

final class _WidgetRead implements PhoneWidgetPreferenceStore {
  _WidgetRead(this.load);

  final Future<PhoneWidgetPreferences> Function() load;

  @override
  Future<PhoneWidgetPreferences> read() => load();

  @override
  Future<void> write(PhoneWidgetPreferences value) =>
      throw UnsupportedError('Read-only test store.');
}
