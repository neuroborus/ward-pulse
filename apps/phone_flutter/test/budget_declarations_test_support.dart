import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';

final _currentDay = BudgetDeclaration(
  periods: const ['today', 'week', 'month'],
  spendCoverage: BudgetSpendCoverage.currentDay,
  automaticPollMinimum: const Duration(minutes: 5),
);
final _none = BudgetDeclaration(
  periods: const [],
  spendCoverage: BudgetSpendCoverage.currentDay,
  automaticPollMinimum: const Duration(minutes: 5),
);

/// The declarations the Rust adapters publish, injected so a test does not
/// load them through FFI.
final shippedBudgetDeclarations = budgetDeclarationsWith();

/// [shippedBudgetDeclarations] with whole sources replaced by [overrides].
BudgetDeclarations budgetDeclarationsWith([
  Map<String, BudgetDeclaration> overrides = const {},
]) {
  return BudgetDeclarations({
    'openai.plan': _none,
    'openai.platform': _currentDay,
    'anthropic.plan': _none,
    'anthropic.platform': BudgetDeclaration(
      periods: const ['week', 'month'],
      spendCoverage: BudgetSpendCoverage.completedDays,
      automaticPollMinimum: const Duration(minutes: 1),
    ),
    'cursor.plan': _none,
    'cursor.platform': _currentDay,
    mockBudgetSourceKey: BudgetDeclaration(
      periods: _currentDay.periods,
      spendCoverage: _currentDay.spendCoverage,
    ),
    ...overrides,
  });
}

/// Anthropic Platform declaring Today as well, over completed days.
final anthropicTodayDeclared = budgetDeclarationsWith({
  'anthropic.platform': BudgetDeclaration(
    periods: const ['today', 'week', 'month'],
    spendCoverage: BudgetSpendCoverage.completedDays,
    automaticPollMinimum: const Duration(minutes: 1),
  ),
});

/// Serves [declarations], or [shippedBudgetDeclarations], wherever the app
/// reads [BudgetDeclarations.current] until the current test ends.
void injectBudgetDeclarations([BudgetDeclarations? declarations]) {
  BudgetDeclarations.debugOverride = declarations ?? shippedBudgetDeclarations;
  addTearDown(() => BudgetDeclarations.debugOverride = null);
}
