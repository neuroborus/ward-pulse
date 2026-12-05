import '../dashboard/dashboard_models.dart';
import '../dashboard/provider_status_severity.dart';
import '../providers/budget_declarations.dart';

/// Phone-local provenance for a value actually displayed by a surface.
typedef SurfaceDataContributor =
    ({ProviderSnapshot account, ProviderStatus status});

/// Preserve the Dashboard rollup unless it includes a phone-only account.
ProviderStatus sharedSurfaceStatus(
  DashboardSnapshot snapshot,
  BudgetDeclarations declarations,
) {
  final statuses = [
    for (final account in snapshot.accounts)
      if (!declarations.isPhoneOnly(account)) account.status,
  ];
  if (statuses.length == snapshot.accounts.length) {
    return snapshot.overallStatus;
  }
  if (statuses.isNotEmpty) return worstProviderStatus(statuses);

  // A phone-only account leaves the shared surfaces idle unless a shared
  // connection failed before it could contribute an account.
  final hasSharedFailure = snapshot.reportingOutcomes.any((outcome) {
    final source = declarations.forSource(outcome.connection.storageKey);
    return outcome.failed && source?.isPhoneOnly != true;
  });
  return hasSharedFailure ? ProviderStatus.unknown : ProviderStatus.ok;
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
