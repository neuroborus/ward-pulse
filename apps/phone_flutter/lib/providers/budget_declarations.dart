import 'dart:convert';

import '../dashboard/dashboard_models.dart';
import 'provider_connection.dart';

/// Source key of the bundled mock data, which has no Providers connection.
const mockBudgetSourceKey = 'mock.plan';

/// How far a source's reported spend reaches when it is captured.
enum BudgetSpendCoverage {
  /// Spend includes the in-progress UTC day.
  currentDay,

  /// Spend ends at the last completed UTC day; the current day is never
  /// reported.
  completedDays,
}

/// The budget periods one source reports spend for.
final class BudgetDeclaration {
  BudgetDeclaration({
    required Iterable<String> periods,
    required this.spendCoverage,
  }) : periods = List.unmodifiable(periods);

  /// [BudgetState.period] names in display order.
  final List<String> periods;
  final BudgetSpendCoverage spendCoverage;
}

/// Each source's [BudgetDeclaration], keyed by connection storage key.
///
/// The declaration alone decides which budget periods a source offers; current
/// data never adds or removes one.
final class BudgetDeclarations {
  BudgetDeclarations(Map<String, BudgetDeclaration> bySource)
    : _bySource = Map.unmodifiable(bySource);

  /// Parses `loadBudgetDeclarationsJson()` output.
  factory BudgetDeclarations.fromJson(String json) {
    final decoded = jsonDecode(json) as Map<String, dynamic>;
    return BudgetDeclarations({
      for (final MapEntry(:key, :value) in decoded.entries)
        key: _declarationFromJson(value as Map<String, dynamic>),
    });
  }

  final Map<String, BudgetDeclaration> _bySource;

  /// Periods [sourceKey] declares; empty for an undeclared source.
  List<String> periodsOf(String sourceKey) =>
      _bySource[sourceKey]?.periods ?? const [];

  bool declares(String sourceKey, String period) =>
      periodsOf(sourceKey).contains(period);

  bool countsCompletedDays(String sourceKey) =>
      _bySource[sourceKey]?.spendCoverage == BudgetSpendCoverage.completedDays;

  /// The source whose declaration speaks for [account], or null.
  ///
  /// An explicit connection key must belong to the account's provider token;
  /// without one, only tokens that name a single source resolve.
  String? sourceKeyOf(ProviderSnapshot account) {
    final key = account.connection;
    if (key == null) {
      return switch (account.provider) {
        'openai' => ProviderConnections.openAiPlatform.storageKey,
        'codex' => ProviderConnections.codexPlan.storageKey,
        'mock' => mockBudgetSourceKey,
        _ => null,
      };
    }
    final provider =
        key == mockBudgetSourceKey
            ? 'mock'
            : ProviderConnectionId.fromStorageKey(key)?.legacyProvider;
    return provider == account.provider ? key : null;
  }
}

BudgetDeclaration _declarationFromJson(Map<String, dynamic> json) =>
    BudgetDeclaration(
      periods: (json['periods'] as List).cast<String>(),
      spendCoverage: BudgetSpendCoverage.values.byName(
        json['spendCoverage'] as String,
      ),
    );

/// `Through YYYY-MM-DD UTC`: the last UTC day a completed-days source counted.
String budgetCoverageText(DateTime endExclusive) {
  final end = endExclusive.toUtc();
  final last = DateTime.utc(end.year, end.month, end.day - 1);
  String two(int value) => value.toString().padLeft(2, '0');
  return 'Through ${last.year}-${two(last.month)}-${two(last.day)} UTC';
}
