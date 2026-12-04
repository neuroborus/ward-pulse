import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/dashboard/phone_live_bindings.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';

final _currentDay = BudgetDeclaration(
  periods: const ['today', 'week', 'month'],
  spendCoverage: BudgetSpendCoverage.currentDay,
);
final _none = BudgetDeclaration(
  periods: const [],
  spendCoverage: BudgetSpendCoverage.currentDay,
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
    ),
    'cursor.plan': _none,
    'cursor.platform': _currentDay,
    mockBudgetSourceKey: _currentDay,
    ...overrides,
  });
}

/// Anthropic Platform declaring Today as well, over completed days.
final anthropicTodayDeclared = budgetDeclarationsWith({
  'anthropic.platform': BudgetDeclaration(
    periods: const ['today', 'week', 'month'],
    spendCoverage: BudgetSpendCoverage.completedDays,
  ),
});

/// Serves [declarations], or [shippedBudgetDeclarations], wherever the app
/// reads [PhoneLiveBindings.budgetDeclarations] until the current test ends.
void injectBudgetDeclarations([BudgetDeclarations? declarations]) {
  PhoneLiveBindings.debugBudgetDeclarationsOverride =
      declarations ?? shippedBudgetDeclarations;
  addTearDown(() => PhoneLiveBindings.debugBudgetDeclarationsOverride = null);
}
