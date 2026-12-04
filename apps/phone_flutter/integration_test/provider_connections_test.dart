import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:ward_pulse_phone/app/ward_pulse_app.dart';
import 'package:ward_pulse_phone/dashboard/connection_snapshot_cache.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_repository.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_screen.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/providers/credential_dialog.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/providers/provider_connection_row.dart';
import 'package:ward_pulse_phone/providers/provider_credential_store.dart';
import 'package:ward_pulse_phone/providers/providers_screen.dart';
import 'package:ward_pulse_phone/providers/scoped_reporting_credential.dart';
import 'package:ward_pulse_phone/settings/settings_screen.dart';
import 'package:ward_pulse_phone/settings/watch_ring_preferences.dart';
import 'package:ward_pulse_phone/sync/data_mode.dart';
import 'package:ward_pulse_phone/sync/foreground_activity.dart';
import 'package:ward_pulse_phone/sync/provider_reporting.dart';
import 'package:ward_pulse_phone/sync/provider_reporting_clients.dart';
import 'package:ward_pulse_phone/sync/watch_sync_service.dart';

const _wallet = ProviderConnections.deepSeekPlatform;
const _workspace = ProviderConnections.openRouterPlatform;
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
        'workspace_id': 'workspace-example',
        'group_by': 'workspace',
      }),
    );
    final saveBarrier = _WalletSaveBarrier();
    final workspaceReply = _ReplyGate<ProviderStreamResponse>();
    final retry = _ReplyGate<void>();
    final beforeSend = _ReplyGate<void>();
    final inFlight = _ReplyGate<ProviderStreamResponse>();
    final held = _ReplyGate<ProviderStreamResponse>();
    final capturedAt = DateTime.utc(2026, 12, 3, phase == 'save' ? 11 : 12);
    final elapsed = Stopwatch()..start();
    final workspaceDay = capturedAt.subtract(const Duration(days: 1));
    final authority = MethodChannelDataModeAuthority();
    final originalOverrides = HttpOverrides.current;
    HttpOverrides.global = _NoProviderNetwork();
    addTearDown(() => HttpOverrides.global = originalOverrides);
    final live = PhoneLiveBindings.create(
      cachePlatform: saveBarrier,
      clock: () => capturedAt.add(elapsed.elapsed),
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
    var converted = false;
    Future<void> capture(String name) async {
      if (!converted) {
        await binding.convertFlutterSurfaceToImage();
        converted = true;
        await tester.pump();
      }
      expect(await binding.takeScreenshot('deepseek-$phase-$name'), isNotEmpty);
    }

    expect((await authority.read()).mode, DataMode.live);
    try {
      await tester.pumpWidget(
        WardPulseApp(
          repository: live.repository,
          credentialStore: store,
          rejectionNotices: live.rejectionNotices,
          codexAccountService: live.codexAccountService,
          claudeAccountService: live.claudeAccountService,
          claudePlanPaused: live.claudePlanPaused,
          enabledConnections: live.enabledConnections,
          foregroundReportingChecks: live.foregroundReportingChecks,
          scheduleHeadlessSync: (_) async {},
          watchSyncService: const _IsolatedWatch(),
          modeAuthority: authority,
          debugDataAvailable: true,
          demoRepository: const NoProvidersDashboardRepository(),
          mockRepository: const NoProvidersDashboardRepository(),
        ),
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

        final sibling =
            ScopedReportingCredential(
              scope: 'workspace-example',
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
        expect(ui.inWallet(find.text('Key rejected')), findsNothing);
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
                  'workspace_id': 'workspace-example',
                  'model': 'example/model',
                  'requests': 7,
                },
              ],
            }),
          ),
        );
        await ui.expectWorkspaceWithoutWallet();
        final workspaceCache = ConnectionSnapshotCache(
          connection: _workspace.storageKey,
          platform: live.cachePlatform,
          readCredentialVersion: () => store.readVersion(_workspace),
        );
        final workspace =
            (await workspaceCache.capture()).record!.snapshot.accounts.single;
        expect(workspace.source, _workspace);
        expect(workspace.buckets.single.requests, 7);
        expect(workspaceTransport.opens, 1);
        expect(workspaceTransport.sends, 1);
        expect(workspaceTransport.matchesRequests, isTrue);
        cases.add('in-flight-workspace-survives-deletion');
        await store.deleteSecret(_workspace);
      }
      expect(transport.matchesRequests, isTrue);
      expect(workspaceTransport.opens, phase == 'save' ? 0 : 1);
      binding.reportData!['walletRequests'] = transport.sends;
      binding.reportData!['siblingRequests'] = workspaceTransport.opens;
    } finally {
      saveBarrier.release();
      workspaceReply.cancel();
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

  void release() {
    holdNextActivation = false;
    if (!_released.isCompleted) _released.complete();
  }

  @override
  Future<Object?> invoke(String method, Map<String, Object?> arguments) async {
    if (holdNextActivation &&
        method == 'finish' &&
        arguments['connection'] == _wallet.storageKey &&
        arguments['operation'] == 'activate') {
      holdNextActivation = false;
      entered.complete();
      await _released.future;
    }
    return const MethodChannelConnectionCachePlatform().invoke(
      method,
      arguments,
    );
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
  _ProviderUi(this.tester, this.store);

  final WidgetTester tester;
  final SecureProviderCredentialStore store;
  final wallet = find.text('Platform wallet');

  Finder inWallet(Finder target) => find.descendant(
    of: find.ancestor(of: wallet, matching: find.byType(ProviderConnectionRow)),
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
        fail([
          description,
          if (timeoutFacts != null) timeoutFacts(),
        ].join(' '));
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
    bool Function()? ready,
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
                  : next.clamp(
                    position.minScrollExtent,
                    position.maxScrollExtent,
                  ).toDouble(),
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
              'Wallet visible: ${wallet.hitTestable().evaluate().length}.',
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

  Future<void> _waitForEdit() async {
    final row = find.ancestor(
      of: wallet,
      matching: find.byType(ProviderConnectionRow),
    );
    await _showInList(
      _providers,
      wallet,
      ready: () =>
          row.evaluate().length == 1 &&
          tester.widget<ProviderConnectionRow>(row).onTap != null,
      description: 'Wallet can be edited.',
    );
  }

  Future<void> _openEditor() async {
    await _openProviders();
    await _waitForEdit();
    await _tap(wallet);
    await _until(
      () => find.byType(CredentialDialog).evaluate().isNotEmpty,
      'Key dialog opened.',
    );
  }

  Future<void> submitWalletSave(String value) async {
    await _openProviders();
    await _waitForEdit();
    final providers = tester.widget<ProvidersScreen>(
      find.byType(ProvidersScreen),
    );
    await providers.onSaveReportingCredential!(
      _wallet,
      CredentialChange.save(value),
    );
  }

  Future<void> save(String value) async {
    await _openEditor();
    final field =
        find
            .descendant(
              of: find.byType(CredentialDialog),
              matching: find.byType(TextFormField),
            )
            .first;
    await tester.ensureVisible(field);
    await tester.enterText(field, value);
    await _tap(find.widgetWithText(FilledButton, 'Save'));
    await _until(
      () => find.byType(CredentialDialog).evaluate().isEmpty,
      'Key dialog closed.',
    );
    await _until(
      () async => await store.readSecret(_wallet) == value,
      'Persisted wallet key matches the synthetic input.',
    );
    await _waitForEdit();
  }

  Future<void> remove() async {
    await _openEditor();
    await _tap(find.widgetWithText(TextButton, 'Remove'));
    await _until(
      () => find.byType(CredentialDialog).evaluate().isEmpty,
      'Key dialog closed.',
    );
    await _until(
      () async => await store.readSecret(_wallet) == null,
      'Persisted wallet key is absent.',
    );
  }

  Finder get _refresh => inWallet(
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
    anchor: wallet,
    ready: () =>
        _refresh.evaluate().length == 1 &&
        tester.widget<IconButton>(_refresh).onPressed != null,
    description: 'Wallet refresh is enabled.',
  );

  Future<void> expectRowText(String text) async {
    await _openProviders();
    await _showInList(
      _providers,
      inWallet(find.text(text)),
      anchor: wallet,
      description: 'Wallet shows $text.',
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

  Future<void> expectWorkspaceWithoutWallet() async {
    await _tab('Dashboard');
    final dashboard = find.byType(DashboardScreen);
    await _until(
      () {
        if (dashboard.evaluate().length != 1) return false;
        final snapshot = tester.widget<DashboardScreen>(dashboard).snapshot;
        return snapshot.accounts.length == 1 &&
            snapshot.accounts.single.source == _workspace &&
            snapshot.accounts.single.buckets.single.requests == 7;
      },
      'Dashboard shows the retained Workspace report and has cleared the wallet.',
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
