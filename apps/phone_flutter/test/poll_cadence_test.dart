import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';
import 'package:ward_pulse_phone/providers/connection_lifecycle.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/sync/automatic_poll.dart';
import 'package:ward_pulse_phone/sync/poll_cadence.dart';

import 'budget_declarations_test_support.dart';

/// Rust owns the cadence, so these tests read the constants from its source.
void main() {
  setUp(injectBudgetDeclarations);
  test(
    'automatic origins use provider floors and reset ignores the hourly preference',
    () async {
      final periodic = AutomaticPollContext(
        readInterval: () async => Duration.zero,
      );
      expect(
        await periodic.interval('anthropic.platform'),
        const Duration(minutes: 1),
      );
      expect(
        await periodic.interval('openai.platform'),
        const Duration(minutes: 5),
      );
      final hourly = AutomaticPollContext(
        readInterval: () async => const Duration(minutes: 60),
      );
      expect(
        await hourly.interval('anthropic.platform'),
        const Duration(minutes: 60),
      );
      final reset = AutomaticPollContext(
        origin: AutomaticPollOrigin.resetWake,
        readInterval:
            () async =>
                throw StateError('Reset must not wait for the preference'),
      );
      expect(
        await reset.interval('anthropic.platform'),
        const Duration(minutes: 5),
      );
      expect(await reset.interval('cursor.plan'), const Duration(minutes: 5));
    },
  );
  test(
    'automatic cadence requires a registered phone route and a floor',
    () async {
      BudgetDeclarations.debugOverride = budgetDeclarationsWith({
        'openai.platform': BudgetDeclaration(
          periods: const ['month'],
          spendCoverage: BudgetSpendCoverage.currentDay,
        ),
      });
      final poll = AutomaticPollContext(
        readInterval: () async => const Duration(minutes: 15),
        enabledConnections: livePhoneConnections(debugMode: false),
      );
      expect(await poll.interval('openrouter.platform'), isNull);
      expect(await poll.interval('openai.platform'), isNull);
      expect(AutomaticPollContext.resetInterval('openai.platform'), isNull);
      expect(
        AutomaticPollContext.resetInterval(
          'openrouter.platform',
          enabledConnections: livePhoneConnections(debugMode: false),
        ),
        isNull,
      );
      expect(
        await poll.interval('cursor.platform'),
        const Duration(minutes: 15),
      );
    },
  );

  test(
    'registered workspace activity uses its floor and respects foreground-only routes',
    () async {
      const openRouter = ProviderConnections.openRouterPlatform;
      const foreground = ProviderConnectionId.googleGeminiApiPlatform;
      const reserved = ProviderConnectionId.deepSeekPlan;
      BudgetDeclarations.debugOverride = budgetDeclarationsWith({
        foreground.storageKey: BudgetDeclaration(
          periods: const [],
          spendCoverage: BudgetSpendCoverage.currentDay,
          supportsRequests: true,
          supportsUsageBuckets: true,
        ),
      });
      final live = PhoneLiveBindings.create();
      expect(live.enabledConnections, contains(openRouter));
      final admittedRoutes = {...live.enabledConnections, foreground};
      final poll = AutomaticPollContext(
        readInterval: () async => const Duration(minutes: 1),
        enabledConnections: admittedRoutes,
      );
      expect(
        await poll.interval(openRouter.storageKey),
        const Duration(minutes: 5),
      );
      for (final source in [foreground, reserved]) {
        expect(await poll.interval(source.storageKey), isNull);
        expect(
          AutomaticPollContext.resetInterval(
            source.storageKey,
            enabledConnections: admittedRoutes,
          ),
          isNull,
        );
      }
    },
  );

  test(
    'an effectively paused route keeps its row without admission or reset cadence',
    () async {
      final live = PhoneLiveBindings.create(claudePlanPaused: true);
      final source = ProviderConnections.claudePlan;
      final key = source.storageKey;
      final poll = AutomaticPollContext(
        readInterval: () async => const Duration(minutes: 15),
      );
      expect(
        providerConnectionCatalog().map((entry) => entry.id),
        contains(source),
      );
      expect(live.enabledConnections, isNot(contains(source)));
      expect(
        live.enabledConnections,
        contains(ProviderConnections.anthropicPlatform),
      );

      final storage = ConnectionCredentialStorage(
        connection: key,
        legacyKey: 'synthetic-unused-key',
        principal: (value) => value,
        platform: _NoClaimPlatform(),
      );
      await poll.run(() async {
        await expectLater(
          storage.admitAutomatic(CredentialVersion({})),
          throwsA(isA<AutomaticPollSkipped>()),
        );
        poll.automaticAt[key] = DateTime.utc(2026, 12, 3);
        expect(poll.resetEligibleAt(key), isNull);
      }, enabledConnections: live.enabledConnections);
      expect(poll.attempted, isEmpty);
      expect(poll.skipped[key]?.nextEligible, isNull);
      expect(
        AutomaticPollContext.resetInterval(
          key,
          enabledConnections: live.enabledConnections,
        ),
        isNull,
      );
    },
  );

  final rust =
      File('../../core/ward-pulse-providers/src/poll.rs').readAsStringSync();

  test('mirrors the Rust slider bounds', () {
    expect(
      PollCadence.minRefreshMinutes,
      _rustMinutes(rust, 'GLOBAL_REFRESH_MIN'),
    );
    expect(
      PollCadence.maxRefreshMinutes,
      _rustMinutes(rust, 'GLOBAL_REFRESH_MAX'),
    );
    expect(
      PollCadence.defaultRefreshMinutes,
      inInclusiveRange(
        PollCadence.minRefreshMinutes,
        PollCadence.maxRefreshMinutes,
      ),
    );
  });

  test('mirrors the Rust Cursor freshness note', () {
    expect(PollCadence.cursorFreshnessNote, _rustFreshnessNote(rust));
  });

  test('exposes segmented refresh stops', () {
    expect(
      PollCadence.refreshIntervalStops.first,
      PollCadence.minRefreshMinutes,
    );
    expect(
      PollCadence.refreshIntervalStops.last,
      PollCadence.maxRefreshMinutes,
    );
    expect(
      PollCadence.refreshIntervalStops,
      contains(PollCadence.defaultRefreshMinutes),
    );
    expect(PollCadence.refreshIntervalStops, [
      5,
      6,
      7,
      8,
      9,
      10,
      11,
      12,
      13,
      14,
      15,
      20,
      25,
      30,
      40,
      50,
      60,
    ]);
  });

  test('clamps and snaps a requested interval onto a slider stop', () {
    expect(PollCadence.clampMinutes(1), PollCadence.minRefreshMinutes);
    expect(PollCadence.clampMinutes(30), 30);
    expect(PollCadence.clampMinutes(600), PollCadence.maxRefreshMinutes);
    expect(PollCadence.clampMinutes(17), 15);
    expect(PollCadence.clampMinutes(18), 20);
    expect(PollCadence.clampMinutes(33), 30);
    expect(PollCadence.clampMinutes(35), 40);
    expect(PollCadence.clampMinutes(36), 40);
  });

  test(
    'headless interval respects the Android 15-minute WorkManager floor',
    () {
      expect(PollCadence.headlessMinRefreshMinutes, 15);
      expect(
        PollCadence.headlessInterval(const Duration(minutes: 5)),
        const Duration(minutes: 15),
      );
      expect(
        PollCadence.headlessInterval(const Duration(minutes: 14)),
        const Duration(minutes: 15),
      );
      expect(
        PollCadence.headlessInterval(const Duration(minutes: 15)),
        const Duration(minutes: 15),
      );
      expect(
        PollCadence.headlessInterval(const Duration(minutes: 20)),
        const Duration(minutes: 20),
      );
      expect(
        PollCadence.headlessInterval(const Duration(minutes: 60)),
        const Duration(minutes: 60),
      );
    },
  );
}

int _rustMinutes(String source, String constant) {
  final match = RegExp(
    '$constant: Duration = Duration::from_secs\\((\\d+) \\* 60\\);',
  ).firstMatch(source);
  expect(match, isNotNull, reason: 'whole-minute $constant not found in Rust');
  return int.parse(match!.group(1)!);
}

String _rustFreshnessNote(String source) {
  final match = RegExp(
    r'CURSOR_USAGE_FRESHNESS_NOTE: &str =\s*"([^"]*)";',
  ).firstMatch(source);
  expect(match, isNotNull, reason: 'freshness note not found in Rust');
  return match!.group(1)!;
}

final class _NoClaimPlatform implements ConnectionCachePlatform {
  @override
  Future<Object?> invoke(String method, Map<String, Object?> arguments) async =>
      fail('A paused route must not reach native admission: $method');
}
