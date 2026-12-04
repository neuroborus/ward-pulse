import 'package:flutter_test/flutter_test.dart';
import 'package:ward_pulse_phone/providers/budget_declarations.dart';

const _allPeriods = ['today', 'week', 'month'];

const codexPlanIds = [
  AllowanceId.suffix('-primary'),
  AllowanceId.suffix('-secondary'),
];
const codexPurchasedIds = [AllowanceId.exact('codex-purchased-credits')];
const claudePlanIds = [
  AllowanceId.exact('claude-five-hour'),
  AllowanceId.exact('claude-seven-day'),
  AllowanceId.exact('claude-seven-day-opus'),
  AllowanceId.exact('claude-seven-day-sonnet'),
  AllowanceId.exact('claude-seven-day-fable'),
];
const claudePurchasedIds = [AllowanceId.exact('claude-extra-usage')];
const cursorPlanIds = [
  AllowanceId.exact('cursor-plan'),
  AllowanceId.exact('cursor-plan-models'),
  AllowanceId.exact('cursor-plan-other'),
];
const cursorPurchasedIds = [AllowanceId.exact('cursor-on-demand')];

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
      planAllowanceIds: codexPlanIds,
      purchasedAllowanceIds: codexPurchasedIds,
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
      planAllowanceIds: claudePlanIds,
      purchasedAllowanceIds: claudePurchasedIds,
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
      planAllowanceIds: cursorPlanIds,
      purchasedAllowanceIds: cursorPurchasedIds,
    ),
    'cursor.platform': BudgetDeclaration(
      periods: _allPeriods,
      spendCoverage: BudgetSpendCoverage.currentDay,
      automaticPollMinimum: const Duration(minutes: 5),
      supportsUsageBuckets: true,
      supportsBucketCost: true,
      supportsRequests: true,
    ),
    'openrouter.plan': BudgetDeclaration(
      periods: const [],
      spendCoverage: BudgetSpendCoverage.currentDay,
      phoneDailyCountAllowanceId: 'free-model-daily-requests',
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
        planAllowanceIds: const [
          AllowanceId.exact('five-hour'),
          AllowanceId.exact('weekly'),
        ],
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
