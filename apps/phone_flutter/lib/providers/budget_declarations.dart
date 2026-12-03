import 'dart:convert';

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart'
    show loadBudgetDeclarationsJson;

import '../dashboard/dashboard_models.dart';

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
    this.automaticPollMinimum,
  }) : periods = List.unmodifiable(periods);

  /// [BudgetState.period] names in display order.
  final List<String> periods;
  final BudgetSpendCoverage spendCoverage;

  /// Null for sources without automatic polling.
  final Duration? automaticPollMinimum;
}

/// Each source's [BudgetDeclaration], keyed by connection storage key.
///
/// The declaration alone decides which budget periods a source offers; current
/// data never adds or removes one.
final class BudgetDeclarations {
  BudgetDeclarations(Map<String, BudgetDeclaration> bySource)
    : _bySource = Map.unmodifiable(bySource);

  /// Shared per-isolate declaration feed for foreground and headless work.
  static BudgetDeclarations get current => debugOverride ?? _current;
  static final _current = BudgetDeclarations.fromJson(
    loadBudgetDeclarationsJson(),
  );

  @visibleForTesting
  static BudgetDeclarations? debugOverride;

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

  Duration? automaticPollMinimumOf(String sourceKey) =>
      _bySource[sourceKey]?.automaticPollMinimum;

  /// The source whose declaration speaks for [account], or null.
  String? sourceKeyOf(ProviderSnapshot account) {
    if (account.provider == 'mock' &&
        (account.connection == null ||
            account.connection == mockBudgetSourceKey)) {
      return mockBudgetSourceKey;
    }
    return account.source?.storageKey;
  }
}

BudgetDeclaration _declarationFromJson(Map<String, dynamic> json) {
  final seconds = json['automaticPollMinimumSeconds'];
  return BudgetDeclaration(
    periods: (json['periods'] as List).cast<String>(),
    spendCoverage: BudgetSpendCoverage.values.byName(
      json['spendCoverage'] as String,
    ),
    automaticPollMinimum:
        seconds is int && seconds > 0 ? Duration(seconds: seconds) : null,
  );
}

/// `Through YYYY-MM-DD UTC`: the last UTC day a completed-days source counted.
String budgetCoverageText(DateTime endExclusive) {
  final end = endExclusive.toUtc();
  final last = DateTime.utc(end.year, end.month, end.day - 1);
  String two(int value) => value.toString().padLeft(2, '0');
  return 'Through ${last.year}-${two(last.month)}-${two(last.day)} UTC';
}
