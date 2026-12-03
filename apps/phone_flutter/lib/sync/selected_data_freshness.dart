import '../dashboard/dashboard_models.dart';
import '../dashboard/provider_status_severity.dart';
import '../providers/budget_declarations.dart';

/// Phone-local provenance for a value actually displayed by a surface.
typedef SurfaceDataContributor =
    ({ProviderSnapshot account, ProviderStatus status});

/// Preserve the Dashboard rollup unless it includes a phone-only wallet.
ProviderStatus sharedSurfaceStatus(
  DashboardSnapshot snapshot,
  BudgetDeclarations declarations,
) {
  final statuses = [
    for (final account in snapshot.accounts)
      if (!declarations.isPhoneOnlyWallet(account)) account.status,
  ];
  return statuses.length == snapshot.accounts.length
      ? snapshot.overallStatus
      : worstProviderStatus(statuses);
}

/// Retained accounts can be stale while their last successful metrics stay OK.
/// Aggregate status is useful only when there are no displayed contributors.
bool selectedDataIsStale(
  ProviderStatus fallbackStatus,
  Iterable<SurfaceDataContributor> contributors,
) {
  var hasContributors = false;
  for (final contributor in contributors) {
    hasContributors = true;
    if (contributor.account.status == ProviderStatus.stale ||
        contributor.status == ProviderStatus.stale) {
      return true;
    }
  }
  return !hasContributors && fallbackStatus == ProviderStatus.stale;
}
