import 'dashboard_models.dart';
import 'phone_live_bindings.dart';

/// Combined Dashboard sections supported by the connected sources.
final class ConnectedCapabilities {
  const ConnectedCapabilities({
    required this.showBudgets,
    required this.showAllowances,
    required this.showUsageHistory,
    required this.showModelUsage,
    required this.isMock,
  });

  factory ConnectedCapabilities.fromAccounts(List<ProviderSnapshot> accounts) {
    var showBudgets = false;
    var showAllowances = false;
    var showUsageHistory = false;
    var showModelUsage = false;
    var isMock = false;
    final declarations = PhoneLiveBindings.budgetDeclarations;

    for (final account in accounts) {
      final source = declarations.forAccount(account);
      isMock |= account.provider == 'mock';
      if (source != null) {
        showBudgets |= source.periods.isNotEmpty;
        showAllowances |=
            source.supportsPlanAllowances ||
            source.supportsPurchasedAllowances ||
            source.phoneDailyCountAllowanceId != null;
        showUsageHistory |= source.supportsUsageHistory;
        showModelUsage |= source.supportsModelBreakdown;
      } else if (declarations.displaysLegacyReadings(account)) {
        showAllowances |= declarations.showsLegacyAllowances(account);
        showUsageHistory |= account.buckets.isNotEmpty;
        showModelUsage |= account.modelBreakdown.isNotEmpty;
      }
    }

    return ConnectedCapabilities(
      showBudgets: showBudgets,
      showAllowances: showAllowances,
      showUsageHistory: showUsageHistory,
      showModelUsage: showModelUsage,
      isMock: isMock,
    );
  }

  final bool showBudgets;
  final bool showAllowances;
  final bool showUsageHistory;
  final bool showModelUsage;
  final bool isMock;

  bool get showPlanGap => !isMock && !showAllowances;
  bool get showSpendGap => !isMock && !showBudgets;
}
