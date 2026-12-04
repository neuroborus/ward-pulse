import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/connection_snapshot_cache.dart';
import 'package:ward_pulse_phone/dashboard/dashboard_models.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';
import 'package:ward_pulse_phone/sync/poll_cadence.dart';

void main() {
  test('catalog groups plan before platform for every provider', () {
    final catalog = providerConnectionCatalog(
      platformLabels: {
        ProviderConnections.openAiPlatform.storageKey: 'Work org key',
        ProviderConnections.anthropicPlatform.storageKey: 'Console org key',
      },
    );

    expect(catalog.map((connection) => connection.id.storageKey).toList(), [
      'openai.plan',
      'openai.platform',
      'anthropic.plan',
      'anthropic.platform',
      'cursor.plan',
      'cursor.platform',
      'openrouter.plan',
      'openrouter.platform',
      'google.gemini-apps.plan',
      'google.gemini-api.platform',
      'deepseek.platform',
    ]);
    expect(catalog[1].listTitle, 'Work org key');
    expect(
      catalog
          .singleWhere(
            (connection) =>
                connection.id == ProviderConnections.anthropicPlatform,
          )
          .listTitle,
      'Console org key',
    );
    expect(providerFamilyLabel(ProviderFamily.openai), 'OpenAI');
  });

  test('OpenRouter Plan describes the separately entered standard key', () {
    const plan = ProviderConnections.openRouterPlan;
    final row = providerConnectionCatalog().singleWhere(
      (row) => row.id == plan,
    );
    expect(row.secretHint, 'Standard API key');
    expect(row.credentialScopeLabel, isNull);
    expect(row.credentialGuidance, contains('billable inference'));
  });

  test('storage keys round-trip back to their connection id', () {
    expect(
      ProviderConnectionId.fromStorageKey('anthropic.platform'),
      ProviderConnections.anthropicPlatform,
    );
    expect(
      providerConnectionCatalog().map((connection) => connection.id),
      contains(ProviderConnections.anthropicPlatform),
    );
    for (final connection in providerConnectionCatalog()) {
      expect(
        ProviderConnectionId.fromStorageKey(connection.id.storageKey),
        connection.id,
        reason: connection.id.storageKey,
      );
    }
    // Ring ids may carry a key this phone build does not know yet.
    expect(ProviderConnectionId.fromStorageKey('mock.plan'), isNull);
    expect(ProviderConnectionId.fromStorageKey('anthropic'), isNull);
  });

  test('reserved keys decode independently without appearing in Providers', () {
    const keys = {
      'google.antigravity.plan': 'google',
      'deepseek.plan': 'deepseek',
    };
    final sources = <ProviderConnectionId>{};
    for (final MapEntry(key: key, value: token) in keys.entries) {
      final source = ProviderConnectionId.fromStorageKey(key)!;
      expect(sources.add(source), isTrue);
      expect(source.wireProvider, token);
      expect(source.storageKey, key);
      expect(livePhoneConnections(), isNot(contains(source)));
    }
    expect(
      sources.length + providerConnectionCatalog().length,
      ProviderConnectionId.values.length,
    );
  });

  test(
    'explicit Google snapshot round-trips and alone qualifies its cache',
    () {
      final fixture = File('../../fixtures/snapshots/dashboard_google.json');
      final json =
          jsonDecode(fixture.readAsStringSync()) as Map<String, dynamic>;
      final snapshot = DashboardSnapshot.fromJson(json);
      final account = snapshot.accounts.single;
      const source = ProviderConnectionId.googleGeminiApiPlatform;
      final cache = ConnectionSnapshotCache(
        connection: source.storageKey,
        readCredentialVersion: () async => null,
      );
      expect(account.source, source);
      expect(account.buckets.single.requests, 12);
      expect(account.toJson()['provider'], 'google');
      expect(account.toJson()['connection'], source.storageKey);
      expect(
        cache.parse(snapshot.toJsonString()).accounts.single.source,
        source,
      );

      for (final key in [null, 'openai.plan', 'google.future.platform']) {
        final value = {
          ...(account.toJson()..remove('connection')),
          if (key != null) 'connection': key,
        };
        final unresolved = ProviderSnapshot.fromJson(value);
        expect(unresolved.source, isNull);
        expect(unresolved.toJson(), value);
        expect(cache.owns(snapshot.withAccounts([unresolved])), isFalse);
        expect(ProviderConnectionId.alertKey(unresolved.provider, key), isNull);
      }
    },
  );

  test('legacy inference preserves explicit unknown and mismatched keys', () {
    expect(
      ProviderConnectionId.fromSnapshot('openai', null),
      ProviderConnections.openAiPlatform,
    );
    expect(
      ProviderConnectionId.fromSnapshot('codex', null),
      ProviderConnections.codexPlan,
    );
    expect(ProviderConnectionId.fromSnapshot('claude', null), isNull);
    expect(ProviderConnectionId.alertKey('claude', null), 'anthropic.plan');
    for (final key in ['future.plan', 'openai.plan']) {
      expect(ProviderConnectionId.fromSnapshot('claude', key), isNull);
      expect(ProviderConnectionId.alertKey('claude', key), key);
    }
    expect(
      ProviderConnectionId.alertKey('claude', 'google.gemini-apps.plan'),
      isNull,
    );
  });

  test('account authorization rows omit pasted-secret hints', () {
    for (final connection in providerConnectionCatalog()) {
      final accountAuthorization =
          connection.requiresAction ||
          connection.id == ProviderConnections.codexPlan ||
          connection.id == ProviderConnections.claudePlan ||
          connection.id == ProviderConnections.cursorPlan;
      expect(
        connection.secretHint == null,
        accountAuthorization,
        reason: connection.id.storageKey,
      );
    }
  });

  test('Cursor plan catalog copy is dashboard sign-in, not paste/OAuth', () {
    final cursorPlan = providerConnectionCatalog().singleWhere(
      (connection) => connection.id == ProviderConnections.cursorPlan,
    );
    expect(cursorPlan.subtitle, 'Experimental · dashboard sign-in');
    expect(cursorPlan.subtitle.toLowerCase(), isNot(contains('oauth')));
    expect(cursorPlan.subtitle.toLowerCase(), isNot(contains('paste')));
  });

  test('only the Cursor Team Admin API row carries the freshness note', () {
    for (final connection in providerConnectionCatalog()) {
      expect(
        connection.listSubtitle.contains(PollCadence.cursorFreshnessNote),
        connection.id == ProviderConnections.cursorPlatform,
        reason: connection.id.storageKey,
      );
    }
  });

  test('legacy catalog keeps the Rust storage keys', () {
    final catalogKeys =
        providerConnectionCatalog(
          debugMode: false,
        ).map((connection) => connection.id.storageKey).toSet();

    // Mock is debug-only data and has no connection row to configure.
    final rustKeys = _rustConnectionStorageKeys().where(
      (key) => key != 'mock.plan',
    );

    expect(catalogKeys, unorderedEquals(rustKeys));
  });

  test(
    'Gemini API needs an explicit action and has no automatic polling route',
    () {
      const source = ProviderConnectionId.googleGeminiApiPlatform;
      final debugRow = providerConnectionCatalog().singleWhere(
        (row) => row.id == source,
      );
      expect(debugRow.requiresAction, isTrue);
      expect(debugRow.secretHint, isNull);
      expect(
        providerConnectionCatalog(debugMode: false).map((row) => row.id),
        isNot(contains(source)),
      );
      expect(livePhoneConnections(), isNot(contains(source)));
    },
  );

  test('Gemini Apps Plan appears above Gemini API in the Debug catalogue', () {
    const plan = ProviderConnectionId.googleGeminiAppsPlan;
    const api = ProviderConnectionId.googleGeminiApiPlatform;
    final catalog = providerConnectionCatalog(debugMode: true);
    final index = catalog.indexWhere((row) => row.id == plan);
    expect(index, greaterThanOrEqualTo(0));
    expect(catalog[index].requiresAction, isTrue);
    expect(catalog[index + 1].id, api);
    expect(
      providerConnectionCatalog(debugMode: false).map((row) => row.id),
      isNot(contains(plan)),
    );
    expect(livePhoneConnections(debugMode: false), isNot(contains(plan)));
  });

  test('experimental reporting routes follow the Debug gate', () {
    const sources = {
      ProviderConnections.openRouterPlan,
      ProviderConnections.openRouterPlatform,
      ProviderConnections.deepSeekPlatform,
    };
    for (final debugMode in [false, true]) {
      final rows = providerConnectionCatalog(debugMode: debugMode);
      final routes = livePhoneConnections(debugMode: debugMode);
      for (final source in sources) {
        expect(rows.any((row) => row.id == source), debugMode);
        expect(routes.contains(source), debugMode);
      }
    }
  });
}

/// Rust owns the connection keys, so this reads them from its source.
///
/// Scoped to the `connection` module so unrelated constants cannot leak in.
Set<String> _rustConnectionStorageKeys() {
  final source =
      File('../../core/ward-pulse-core/src/model/mod.rs').readAsStringSync();
  final table = RegExp(
    r'pub mod connection \{.*?\n\}',
    dotAll: true,
  ).firstMatch(source);
  expect(table, isNotNull, reason: 'connection module not found in Rust');

  final keys = {
    for (final match in RegExp(r'= "([^"]+)";').allMatches(table!.group(0)!))
      match.group(1)!,
  };
  expect(keys, isNotEmpty, reason: 'no storage keys parsed from Rust');
  return keys;
}
