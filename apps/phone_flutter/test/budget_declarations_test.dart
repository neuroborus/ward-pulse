import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart'
    show loadBudgetDeclarationsJson;
import 'package:ward_pulse_phone/providers/budget_declarations.dart';
import 'package:ward_pulse_phone/providers/provider_connection.dart';

import 'budget_declarations_test_support.dart';

void main() {
  test('the native library declares what tests inject', () {
    final json = loadBudgetDeclarationsJson();
    final loaded = BudgetDeclarations.fromJson(json);
    final sourceKeys = [
      for (final connection in providerConnectionCatalog(debugMode: false))
        connection.id.storageKey,
      ProviderConnectionId.openRouterPlatform.storageKey,
      ProviderConnectionId.googleGeminiAppsPlan.storageKey,
      ProviderConnectionId.googleAntigravityPlan.storageKey,
      ProviderConnectionId.googleGeminiApiPlatform.storageKey,
      ProviderConnectionId.deepSeekPlatform.storageKey,
      mockBudgetSourceKey,
    ];

    // The accessors read a missing source as an empty declaration.
    expect(
      (jsonDecode(json) as Map<String, dynamic>).keys,
      unorderedEquals(sourceKeys),
    );
    for (final key in sourceKeys) {
      expect(
        loaded.periodsOf(key),
        shippedBudgetDeclarations.periodsOf(key),
        reason: key,
      );
      expect(
        loaded.automaticPollMinimumOf(key),
        shippedBudgetDeclarations.automaticPollMinimumOf(key),
        reason: key,
      );
      expect(
        loaded.countsCompletedDays(key),
        shippedBudgetDeclarations.countsCompletedDays(key),
        reason: key,
      );
      final actual = loaded.forSource(key)!;
      final expected = shippedBudgetDeclarations.forSource(key)!;
      expect(
        (
          actual.supportsPlanAllowances,
          actual.supportsPurchasedAllowances,
          actual.supportsPrepaidWallet,
          actual.monthlyPurchasedAllowance,
          actual.supportsUsageBuckets,
          actual.supportsBucketCost,
          actual.supportsTokens,
          actual.supportsRequests,
          actual.supportsUsageModelBreakdown,
          actual.supportsDatedModelHistory,
          actual.supportsCostModelBreakdown,
        ),
        (
          expected.supportsPlanAllowances,
          expected.supportsPurchasedAllowances,
          expected.supportsPrepaidWallet,
          expected.monthlyPurchasedAllowance,
          expected.supportsUsageBuckets,
          expected.supportsBucketCost,
          expected.supportsTokens,
          expected.supportsRequests,
          expected.supportsUsageModelBreakdown,
          expected.supportsDatedModelHistory,
          expected.supportsCostModelBreakdown,
        ),
        reason: key,
      );
    }
    final anthropic = ProviderConnections.anthropicPlatform.storageKey;
    expect(loaded.periodsOf(anthropic), ['week', 'month']);
    expect(loaded.countsCompletedDays(anthropic), isTrue);
    final openRouter =
        loaded.forSource(ProviderConnectionId.openRouterPlatform.storageKey)!;
    expect(openRouter.supportsDatedModelHistory, isTrue);
    expect(openRouter.supportsModelBreakdown, isFalse);
    expect(
      providerConnectionCatalog(
        debugMode: true,
      ).map((connection) => connection.id),
      isNot(contains(ProviderConnectionId.deepSeekPlatform)),
    );
  });
}
