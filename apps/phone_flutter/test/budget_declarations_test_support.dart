import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';

const _allPeriods = ['today', 'week', 'month'];

/// The declarations the Rust adapters publish, injected so a test does not
/// load them through FFI.
final shippedBudgetDeclarations = budgetDeclarationsWith();

/// [shippedBudgetDeclarations] with whole sources replaced by [overrides].
BudgetDeclarations budgetDeclarationsWith([
  Map<String, BudgetDeclaration> overrides = const {},
]) {
  return BudgetDeclarations({
    'openai.plan': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsPlanAllowances: true,
      supportsPurchasedAllowances: true,
      supportsUsageBuckets: true,
      supportsTokens: true,
    ),
    'openai.platform': BudgetDeclaration(
      periods: _allPeriods,
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsUsageBuckets: true,
      supportsBucketCost: true,
      supportsTokens: true,
      supportsRequests: true,
      supportsUsageModelBreakdown: true,
    ),
    'anthropic.plan': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsPlanAllowances: true,
      supportsPurchasedAllowances: true,
      monthlyPurchasedAllowance: (
        id: 'claude-extra-usage',
        label: 'Extra usage',
      ),
    ),
    'anthropic.platform': BudgetDeclaration(
      periods: const ['week', 'month'],
      spendCoverage: BudgetSpendCoverage.completedDays,
      automaticPollMinimum: const Duration(minutes: 1),
      supportsUsageBuckets: true,
      supportsBucketCost: true,
      supportsTokens: true,
      supportsUsageModelBreakdown: true,
    ),
    'cursor.plan': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsPlanAllowances: true,
      supportsPurchasedAllowances: true,
    ),
    'cursor.platform': BudgetDeclaration(
      periods: _allPeriods,
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsUsageBuckets: true,
      supportsBucketCost: true,
      supportsRequests: true,
    ),
    'openrouter.platform': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsUsageBuckets: true,
      supportsTokens: true,
      supportsRequests: true,
      supportsDatedModelHistory: true,
    ),
    for (final key in ['google.gemini-apps.plan', 'google.antigravity.plan'])
      key: BudgetDeclaration(
        periods: const [],
        spendCoverage: BudgetSpendCoverage.currentDay,
        supportsPlanAllowances: true,
      ),
    'google.gemini-api.platform': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      supportsUsageBuckets: true,
      supportsRequests: true,
    ),
    'deepseek.platform': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      supportsPrepaidWallet: true,
    ),
    mockBudgetSourceKey: BudgetDeclaration(
      periods: _allPeriods,
      spendCoverage: BudgetSpendCoverage.currentDay,
      supportsUsageBuckets: true,
      supportsBucketCost: true,
      supportsTokens: true,
      supportsRequests: true,
      supportsUsageModelBreakdown: true,
      supportsCostModelBreakdown: true,
    ),
    ...overrides,
  });
}

/// Anthropic Platform declaring Today as well, over completed days.
final anthropicTodayDeclared = budgetDeclarationsWith({
  'anthropic.platform': BudgetDeclaration(
    periods: _allPeriods,
    spendCoverage: BudgetSpendCoverage.completedDays,
    automaticPollMinimum: const Duration(minutes: 1),
    supportsUsageBuckets: true,
    supportsBucketCost: true,
    supportsTokens: true,
    supportsUsageModelBreakdown: true,
  ),
});

/// Serves [declarations], or [shippedBudgetDeclarations], wherever the app
/// reads [BudgetDeclarations.current] until the current test ends.
void injectBudgetDeclarations([BudgetDeclarations? declarations]) {
  BudgetDeclarations.debugOverride = declarations ?? shippedBudgetDeclarations;
  addTearDown(() => BudgetDeclarations.debugOverride = null);
}
