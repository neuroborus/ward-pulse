import 'package:flutter/material.dart';

import '../app/pull_to_refresh_list.dart';
import '../app/surface_order.dart';
import '../providers/budget_declarations.dart';
import '../providers/connection_lifecycle.dart';
import '../providers/connection_rejection_notice.dart';
import '../providers/provider_connection.dart';
import '../charts/usage_history_chart.dart';
import 'connected_capabilities.dart';
import 'dashboard_models.dart';
import 'phone_live_bindings.dart';
import 'provider_status_color.dart';
import 'provider_status_severity.dart';
import 'status_pill.dart';

/// What the app bar summarizes: the sections a tap can scroll to, never a
/// status computed over something the screen does not show
/// (PHONE_DASHBOARD_DESIGN.md).
typedef DashboardProblems =
    ({int sections, ProviderStatus status, String? first});

DashboardProblems dashboardProblems(
  DashboardSnapshot snapshot, [
  FrozenOrder? order,
  DateTime? now,
]) {
  // The same [order] the screen renders with: `first` is what the app bar
  // scrolls to, and reading it off a different order would skip past a card
  // sitting higher up.
  final flagged = _providerDashboardSections(
    snapshot.accounts,
    order,
    now ?? DateTime.now(),
  ).where((section) => section.flagged > 0).toList(growable: false);
  return (
    sections: flagged.length,
    status: worstProviderStatus(flagged.map((section) => section.status)),
    first: flagged.isEmpty ? null : flagged.first.provider,
  );
}

DateTime? _countStaleAt(ProviderSnapshot account) {
  final observed = account.lastSuccessfulSyncAt?.toUtc();
  return observed == null
      ? null
      : DateTime.utc(observed.year, observed.month, observed.day + 1);
}

/// The next time a visible daily count changes freshness on the Dashboard.
DateTime? dashboardCountRollover(DashboardSnapshot snapshot, DateTime now) {
  final declarations = PhoneLiveBindings.budgetDeclarations;
  DateTime? next;
  for (final account in snapshot.accounts) {
    if (declarations.phoneDailyCountAllowanceOf(account) == null) continue;
    final at = _countStaleAt(account);
    if (at != null && at.isAfter(now) && (next == null || at.isBefore(next))) {
      next = at;
    }
  }
  return next;
}

ProviderStatus _dailyCountStatus(
  ProviderSnapshot account,
  AllowanceState allowance,
  DateTime now,
) {
  final staleAt = _countStaleAt(account);
  return worstProviderStatus([
    account.status,
    allowance.status,
    if (staleAt != null && !now.isBefore(staleAt)) ProviderStatus.stale,
  ]);
}

class DashboardScreen extends StatefulWidget {
  const DashboardScreen({
    super.key,
    required this.snapshot,
    this.configuredBudgetPeriods = const {},
    this.onOpenProviders,
    this.onEditReportingKey,
    this.rejectionNotices = const [],
    this.onRevealConnection,
    this.onDismissRejection,
    this.reveal,
    this.order,
    required this.onRefresh,
    this.statusAt,
  });

  final DashboardSnapshot snapshot;

  /// Positive saved caps by connection. Null means local rules are unavailable.
  final Map<String, Set<String>>? configuredBudgetPeriods;
  final VoidCallback? onOpenProviders;
  final void Function(ProviderConnectionId)? onEditReportingKey;
  final List<ConnectionRejectionNotice> rejectionNotices;
  final void Function(ProviderConnectionId)? onRevealConnection;
  final void Function(ConnectionRejectionNotice)? onDismissRejection;

  /// Keeps the cards where the reader last saw them. Owned by the shell, which
  /// shares it with the app-bar problem badge; `null` ranks afresh every build.
  final FrozenOrder? order;

  /// A section to bring into view, and the tap that asked for it. The token is
  /// what makes a second tap on the same provider scroll again after the reader
  /// has wandered off.
  final ({String provider, int token})? reveal;

  /// Pull-to-refresh reload, shared with the app-bar action.
  final Future<void> Function() onRefresh;
  final DateTime? statusAt;

  @override
  State<DashboardScreen> createState() => _DashboardScreenState();
}

class _DashboardScreenState extends State<DashboardScreen> {
  final _sectionKeys = <String, GlobalKey>{};
  int _revealGeneration = 0;

  @override
  void initState() {
    super.initState();
    // Arriving from another tab builds this screen fresh, so the first request
    // lands here rather than in didUpdateWidget.
    _scheduleReveal(widget.reveal);
  }

  @override
  void didUpdateWidget(DashboardScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.reveal != oldWidget.reveal) {
      _scheduleReveal(widget.reveal);
    }
  }

  void _scheduleReveal(({String provider, int token})? reveal) {
    if (reveal == null) {
      return;
    }
    // The shell clears the input after one frame; only a newer request
    // supersedes accepted work that is still recovering a lazy target.
    final generation = ++_revealGeneration;
    final provider = providerFamilyOf(reveal.provider)?.name ?? reveal.provider;
    var searchFromStart = true;
    void revealAfterLayout(Duration _) {
      if (!mounted || generation != _revealGeneration) {
        return;
      }
      if (_sectionKeys[provider]?.currentContext case final target?) {
        Scrollable.ensureVisible(
          target,
          duration: const Duration(milliseconds: 250),
          // A family can exceed the viewport; fractional alignment would put
          // its heading above the visible area in that case.
          alignment: 0.0,
        );
        return;
      }
      if (!widget.snapshot.accounts.any(
        (account) =>
            (providerFamilyOf(account.provider)?.name ?? account.provider) ==
            provider,
      )) {
        return;
      }
      // The providers Column is one lazy list child. Remount it before
      // aligning the family if scrolling discarded its target context.
      final controller = PrimaryScrollController.maybeOf(context);
      if (controller == null || controller.positions.length != 1) {
        return;
      }
      final position = controller.position;
      final offset =
          searchFromStart
              ? position.minScrollExtent
              : (position.pixels + position.viewportDimension)
                  .clamp(position.minScrollExtent, position.maxScrollExtent)
                  .toDouble();
      if (!searchFromStart && offset <= position.pixels) {
        return;
      }
      searchFromStart = false;
      position.jumpTo(offset);
      WidgetsBinding.instance.addPostFrameCallback(revealAfterLayout);
      WidgetsBinding.instance.scheduleFrame();
    }

    WidgetsBinding.instance.addPostFrameCallback(revealAfterLayout);
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = widget.snapshot;
    final onOpenProviders = widget.onOpenProviders;
    if (snapshot.accounts.isEmpty) {
      if (snapshot.reportingOutcomes.isNotEmpty ||
          widget.rejectionNotices.any((notice) => !notice.dismissed)) {
        return PullToRefreshList(
          onRefresh: widget.onRefresh,
          children: [
            _SyncHeader(
              snapshot: snapshot,
              onEditReportingKey: widget.onEditReportingKey,
              rejectionNotices: widget.rejectionNotices,
              onRevealConnection: widget.onRevealConnection,
              onDismissRejection: widget.onDismissRejection,
            ),
            const SizedBox(height: 16),
            const Text('No reporting data yet.'),
          ],
        );
      }
      return ConnectProviderPrompt(onOpenProviders: onOpenProviders);
    }

    final caps = ConnectedCapabilities.fromAccounts(snapshot.accounts);
    final declarations = PhoneLiveBindings.budgetDeclarations;
    final allAllowances = snapshot.accounts
        .expand(declarations.allowancesOf)
        .toList(growable: false);
    final providerSections = _providerDashboardSections(
      snapshot.accounts,
      widget.order,
      widget.statusAt ?? DateTime.now(),
    );
    final hasVisibleAllowances = allAllowances.isNotEmpty;
    final hasPurchasedAllowance = allAllowances.any(
      (allowance) => allowance.source == AllowanceSource.purchased,
    );
    final showMissingPurchased =
        !hasPurchasedAllowance &&
        snapshot.accounts.any(_showsLegacyPurchasedGap);

    return PullToRefreshList(
      onRefresh: widget.onRefresh,
      children: [
        _SyncHeader(
          snapshot: snapshot,
          onEditReportingKey: widget.onEditReportingKey,
          rejectionNotices: widget.rejectionNotices,
          onRevealConnection: widget.onRevealConnection,
          onDismissRejection: widget.onDismissRejection,
        ),
        const SizedBox(height: 16),
        if (!hasVisibleAllowances &&
            snapshot.accounts.any(declarations.showsLegacyAllowances)) ...[
          EmptyAllowanceCard(
            availableSources:
                allAllowances.map((allowance) => allowance.source).toSet(),
            purchasedSelectedWithoutData: showMissingPurchased,
          ),
          const SizedBox(height: 16),
        ],
        if (providerSections.isNotEmpty) ...[
          _ProviderDashboardSections(
            sections: providerSections,
            sectionKeys: _sectionKeys,
            configuredBudgetPeriods: widget.configuredBudgetPeriods,
            footer:
                showMissingPurchased && hasVisibleAllowances
                    ? MissingPurchasedUsageCard(
                      otherPlansOnly: snapshot.accounts.any(
                        (account) =>
                            declarations
                                .forAccount(account)
                                ?.monthlyPurchasedAllowance !=
                            null,
                      ),
                    )
                    : null,
          ),
          const SizedBox(height: 16),
        ],
        if (caps.showPlanGap) ...[
          _CapabilityGapRow(
            title: 'Plan usage',
            explanation:
                'Connect a Codex plan on the Providers tab to see plan limits.',
            onOpenProviders: onOpenProviders,
          ),
          const SizedBox(height: 16),
        ],
        _SectionHeader(title: 'Alerts'),
        const SizedBox(height: 8),
        if (widget.configuredBudgetPeriods == null)
          const Card(child: ListTile(title: Text('Alerts unavailable')))
        else
          _AlertsPanel(alerts: snapshot.alerts),
        if (caps.showSpendGap) ...[
          const SizedBox(height: 16),
          _CapabilityGapRow(
            title: 'Spend',
            explanation:
                'Connect OpenAI Platform reporting on the Providers tab to see cost and limits.',
            onOpenProviders: onOpenProviders,
          ),
        ],
      ],
    );
  }
}

class ConnectProviderPrompt extends StatelessWidget {
  const ConnectProviderPrompt({super.key, this.onOpenProviders});

  final VoidCallback? onOpenProviders;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              'Connect a provider',
              style: Theme.of(context).textTheme.titleMedium,
            ),
            const SizedBox(height: 8),
            Text(
              'Add a connection on the Providers tab.',
              textAlign: TextAlign.center,
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
              ),
            ),
            if (onOpenProviders != null) ...[
              const SizedBox(height: 16),
              FilledButton(
                onPressed: onOpenProviders,
                child: const Text('Open Providers'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CapabilityGapRow extends StatelessWidget {
  const _CapabilityGapRow({
    required this.title,
    required this.explanation,
    this.onOpenProviders,
  });

  final String title;
  final String explanation;
  final VoidCallback? onOpenProviders;

  Future<void> _showHelp(BuildContext context) async {
    final open = await showDialog<bool>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: Text(title),
            content: Text(explanation),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(context).pop(false),
                child: const Text('Close'),
              ),
              if (onOpenProviders != null)
                FilledButton(
                  onPressed: () => Navigator.of(context).pop(true),
                  child: const Text('Open Providers'),
                ),
            ],
          ),
    );
    if (open == true) {
      onOpenProviders?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Card(
      child: ListTile(
        title: Text(title),
        trailing: IconButton(
          tooltip: 'Why is this hidden?',
          onPressed: () => _showHelp(context),
          icon: const Icon(Icons.help_outline),
        ),
      ),
    );
  }
}

class EmptyAllowanceCard extends StatelessWidget {
  const EmptyAllowanceCard({
    super.key,
    this.availableSources = const {},
    this.purchasedSelectedWithoutData = false,
  });

  final Set<AllowanceSource> availableSources;
  final bool purchasedSelectedWithoutData;

  @override
  Widget build(BuildContext context) {
    final hasPlan = availableSources.contains(AllowanceSource.plan);
    final hasPurchased = availableSources.contains(AllowanceSource.purchased);
    final message = switch ((
      hasPlan,
      hasPurchased,
      purchasedSelectedWithoutData,
    )) {
      (_, _, true) when !hasPlan =>
        'No purchased credits were reported for the connected account.',
      (true, false, _) =>
        'Plan usage is available. Enable Plan usage in Settings to show it.',
      (false, true, _) =>
        'Purchased usage is available. Enable Purchased usage in Settings to show it.',
      (true, true, _) =>
        'Plan and purchased usage are available. Enable them in Settings to show them.',
      _ => 'The provider did not report the selected usage source.',
    };

    return Card(
      child: Padding(padding: const EdgeInsets.all(16), child: Text(message)),
    );
  }
}

class MissingPurchasedUsageCard extends StatelessWidget {
  const MissingPurchasedUsageCard({super.key, this.otherPlansOnly = false});

  final bool otherPlansOnly;

  @override
  Widget build(BuildContext context) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Text(
          otherPlansOnly
              ? 'Purchased usage: no data reported by other connected plans.'
              : 'Purchased usage: none reported. This account has no purchased credits right now.',
        ),
      ),
    );
  }
}

class AllowanceSummaryCard extends StatelessWidget {
  const AllowanceSummaryCard({
    super.key,
    required this.allowance,
    this.title,
    this.accent,
    this.monthlyExtraUsage = false,
    this.dailyCountStatus,
  });

  final AllowanceState allowance;
  final String? title;
  final bool monthlyExtraUsage;

  /// Daily count cards use the effective phone Dashboard status and count layout.
  final ProviderStatus? dailyCountStatus;

  /// Metric identity tint for the progress fill; defaults to theme primary.
  final Color? accent;

  @override
  Widget build(BuildContext context) {
    final status = dailyCountStatus ?? allowance.status;
    final isDailyCount = dailyCountStatus != null;
    final textTheme = Theme.of(context).textTheme;
    final colors = Theme.of(context).colorScheme;
    // Plan bars follow Wear/WFF: fill = remaining capacity (full bar = unused).
    final progress =
        isDailyCount
            ? null
            : switch (allowance.source) {
              AllowanceSource.plan => allowance.remainingFraction,
              AllowanceSource.purchased => allowance.usedFraction,
            };
    final headline = switch (allowance.source) {
      _ when isDailyCount => 'Used: ${allowance.used?.label ?? 'Unavailable'}',
      _ when monthlyExtraUsage =>
        allowance.used == null
            ? 'Monthly usage unavailable'
            : '${allowance.used!.label} used this month',
      AllowanceSource.plan => '${allowance.remainingPercentLabel} left',
      AllowanceSource.purchased when allowance.unlimited => 'Unlimited',
      AllowanceSource.purchased =>
        allowance.remaining?.label ??
            (allowance.usedPercent != null
                ? '${allowance.usedPercentLabel} used'
                : 'Balance unavailable'),
    };
    final detail = switch (allowance.source) {
      _ when isDailyCount =>
        'Limit: ${allowance.limit?.label ?? 'Unavailable'}',
      _ when monthlyExtraUsage =>
        'Monthly cap: ${allowance.limit?.label ?? 'Unavailable'}',
      AllowanceSource.plan when allowance.resetsAt != null =>
        'Resets ${formatLocal(allowance.resetsAt!)}',
      AllowanceSource.plan => 'Reset time unavailable',
      AllowanceSource.purchased when allowance.unlimited => 'No balance limit',
      AllowanceSource.purchased => 'Available balance',
    };

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title ?? allowance.label,
                    style: textTheme.titleMedium,
                  ),
                ),
                // A mark is an exception, never the norm: a column of healthy
                // checkmarks outweighs the one warning the screen was opened
                // for (PHONE_DASHBOARD_DESIGN.md).
                if (status != ProviderStatus.ok) StatusPill(status: status),
              ],
            ),
            const SizedBox(height: 14),
            Text(headline, style: textTheme.headlineSmall),
            if (!isDailyCount &&
                monthlyExtraUsage &&
                allowance.usedPercent != null)
              Text('${allowance.usedPercentLabel} used'),
            if (progress != null) ...[
              const SizedBox(height: 14),
              ClipRRect(
                borderRadius: BorderRadius.circular(4),
                child: LinearProgressIndicator(
                  minHeight: 8,
                  value: progress,
                  color: accent ?? colors.primary,
                  backgroundColor: colors.surfaceContainerHighest,
                ),
              ),
            ],
            const SizedBox(height: 10),
            if (!isDailyCount &&
                !monthlyExtraUsage &&
                allowance.resetsAt != null)
              Tooltip(
                message: formatUtc(allowance.resetsAt!),
                child: Text(detail),
              )
            else
              Text(detail),
            if (isDailyCount)
              Text('Remaining: ${allowance.remaining?.label ?? 'Unavailable'}'),
          ],
        ),
      ),
    );
  }
}

class _SyncHeader extends StatelessWidget {
  const _SyncHeader({
    required this.snapshot,
    this.onEditReportingKey,
    this.rejectionNotices = const [],
    this.onRevealConnection,
    this.onDismissRejection,
  });

  final DashboardSnapshot snapshot;
  final void Function(ProviderConnectionId)? onEditReportingKey;
  final List<ConnectionRejectionNotice> rejectionNotices;
  final void Function(ProviderConnectionId)? onRevealConnection;
  final void Function(ConnectionRejectionNotice)? onDismissRejection;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final updatedAt = formatLocal(snapshot.generatedAt);
    final syncIssue = snapshot.syncIssue;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text('Usage dashboard', style: textTheme.headlineSmall),
        const SizedBox(height: 4),
        Tooltip(
          message: formatUtc(snapshot.generatedAt),
          child: Text(
            snapshot.overallStatus == ProviderStatus.stale
                ? 'Showing previous data · Updated $updatedAt'
                : 'Updated $updatedAt',
          ),
        ),
        ConnectionFeedback(
          outcomes: snapshot.reportingOutcomes,
          issue: syncIssue,
          details: snapshot.syncTooltip,
          rejection: snapshot.syncRejection,
          notices: rejectionNotices,
          onEditKey: onEditReportingKey,
          onRevealConnection: onRevealConnection,
          onDismiss: onDismissRejection,
        ),
      ],
    );
  }
}

/// Shared by normal, empty and failed Dashboard loads. Tombstones suppress only
/// the matching rejection, never current verification or independent failures.
class ConnectionFeedback extends StatelessWidget {
  const ConnectionFeedback({
    super.key,
    this.outcomes = const [],
    this.issue,
    this.details,
    this.showIssueTooltip = true,
    this.rejection,
    this.notices = const [],
    this.onEditKey,
    this.onRevealConnection,
    this.onDismiss,
  });
  final Iterable<ConnectionReportingOutcome> outcomes;
  final DashboardSyncIssue? issue;
  final String? details;
  final bool showIssueTooltip;
  final ConnectionRejection? rejection;
  final List<ConnectionRejectionNotice> notices;
  final void Function(ProviderConnectionId)? onEditKey;
  final void Function(ProviderConnectionId)? onRevealConnection;
  final void Function(ConnectionRejectionNotice)? onDismiss;

  @override
  Widget build(BuildContext context) {
    final color = Theme.of(context).colorScheme.error;
    final visibleOutcomes = outcomes.where(
      (outcome) =>
          outcome.category != ReportingOutcomeCategory.authenticationRejected ||
          !notices.any(
            (notice) =>
                notice.connection == outcome.connection &&
                notice.eventId ==
                    outcome.credentialVersion?.values['committedConnection'],
          ),
    );
    final matched = notices.any((notice) => notice.matches(rejection));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final notice in notices.where((notice) => !notice.dismissed))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Tooltip(
                    message: 'Review ${_noticeLabel(notice)} connection',
                    child: TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: color,
                        alignment: Alignment.centerLeft,
                      ),
                      onPressed:
                          onRevealConnection == null
                              ? null
                              : () => onRevealConnection!(notice.connection),
                      child: Text(
                        '${_noticeLabel(notice)}: a saved connection was rejected. Open Providers to review this connection.',
                      ),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Dismiss ${_noticeLabel(notice)} rejection warning',
                  onPressed:
                      onDismiss == null ? null : () => onDismiss!(notice),
                  icon: const Icon(Icons.close),
                ),
              ],
            ),
          ),
        ReportingFailures(outcomes: visibleOutcomes, onEditKey: onEditKey),
        if (issue != null &&
            !matched &&
            (visibleOutcomes.every((outcome) => !outcome.failed) ||
                issue!.name.startsWith('codex') ||
                issue!.name.startsWith('claude')))
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (showIssueTooltip)
                  Tooltip(
                    message: details ?? issue!.message,
                    child: Icon(Icons.error_outline, color: color, size: 18),
                  )
                else
                  Icon(Icons.error_outline, color: color, size: 18),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(issue!.message, style: TextStyle(color: color)),
                ),
              ],
            ),
          ),
      ],
    );
  }

  String _noticeLabel(ConnectionRejectionNotice notice) {
    final row = providerConnectionCatalog().firstWhere(
      (row) => row.id == notice.connection,
    );
    return '${providerFamilyLabel(row.id.provider)} · ${row.title}';
  }
}

/// The existing sync-feedback area also covers configured connections without
/// accounts. Only classified, phone-local outcomes supply identity and copy.
class ReportingFailures extends StatelessWidget {
  const ReportingFailures({super.key, required this.outcomes, this.onEditKey});
  final Iterable<ConnectionReportingOutcome> outcomes;
  final void Function(ProviderConnectionId)? onEditKey;

  @override
  Widget build(BuildContext context) {
    final failures = {
      for (final outcome in outcomes.where((outcome) => outcome.failed))
        outcome.connection: outcome,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        for (final connection in providerConnectionCatalog())
          if (failures[connection.id] case final outcome?)
            Padding(
              padding: const EdgeInsets.only(top: 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '${outcome.connectionLabel}: ${outcome.label}. ${outcome.supportingCopy}',
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                  if (connection.secretHint != null &&
                      outcome.canEditKey &&
                      onEditKey != null)
                    TextButton(
                      onPressed: () => onEditKey!(outcome.connection),
                      child: const Text('Edit key'),
                    ),
                ],
              ),
            ),
      ],
    );
  }
}

typedef _DailyCount = ({AllowanceState allowance, ProviderStatus status});

class _ProviderDashboardSection {
  const _ProviderDashboardSection({
    required this.provider,
    required this.providerLabel,
    required this.status,
    required this.spent,
    required this.flagged,
    required this.accounts,
    required this.dailyCounts,
  });

  final String provider;
  final String providerLabel;
  final ProviderStatus status;

  /// What this family spent this month, or `null` when its accounts disagree on
  /// a currency. Carried because ordering needs it and a section spans several
  /// accounts, while spend is reported per account.
  final Money? spent;

  /// How many things this section is reporting as unhealthy: one per card that
  /// deviates, or one for an account that deviates without a card of its own —
  /// a platform connection reports spend, not meters, and its trouble would
  /// otherwise have nowhere to show.
  final int flagged;
  final List<ProviderSnapshot> accounts;
  final Map<ProviderSnapshot, _DailyCount> dailyCounts;
}

/// One plaque per known family, with unclassified providers kept as fallbacks.
/// Sources share identity chrome, never their histories or model breakdowns.
List<_ProviderDashboardSection> _providerDashboardSections(
  List<ProviderSnapshot> accounts,
  FrozenOrder? order,
  DateTime now,
) {
  final grouped = <String, List<ProviderSnapshot>>{};
  for (final account in accounts) {
    grouped
        .putIfAbsent(
          providerFamilyOf(account.provider)?.name ?? account.provider,
          () => <ProviderSnapshot>[],
        )
        .add(account);
  }

  final sections = <_ProviderDashboardSection>[];
  for (final entry in grouped.entries) {
    final group = entry.value;
    // Source placement depends on connection/account identity, never copy or
    // quantities. Retain separate accounts even when they share a connection.
    group.sort((left, right) {
      final connection = (left.connection ?? left.provider).compareTo(
        right.connection ?? right.provider,
      );
      return connection != 0
          ? connection
          : left.accountId.compareTo(right.accountId);
    });
    final declarations = PhoneLiveBindings.budgetDeclarations;
    final allowances = group.expand(declarations.allowancesOf);
    final dailyCounts = {
      for (final account in group)
        if (declarations.phoneDailyCountAllowanceOf(account)
            case final allowance?)
          account: (
            allowance: allowance,
            status: _dailyCountStatus(account, allowance, now),
          ),
    };
    final family = providerFamilyOf(group.first.provider);
    sections.add(
      _ProviderDashboardSection(
        provider: entry.key,
        providerLabel:
            family == null
                ? group.first.providerLabel
                : providerFamilyLabel(family),
        spent: _monthSpend(group),
        // A rollup covers what this section renders — its cards and the
        // accounts behind them. Cards alone are not enough: an account can read
        // healthy while a card crossed its own threshold, and it can read
        // warning while reporting no card at all
        // (PHONE_DASHBOARD_DESIGN.md).
        status: worstProviderStatus([
          ...group.map((account) => account.status),
          ...allowances.map((allowance) => allowance.status),
          ...dailyCounts.values.map((count) => count.status),
        ]),
        flagged: group.fold(0, (total, account) {
          final cards =
              [
                for (final allowance in declarations.allowancesOf(account))
                  allowance.status,
                if (dailyCounts[account] case final count?) count.status,
              ].where((status) => status != ProviderStatus.ok).length;
          if (cards > 0) {
            return total + cards;
          }
          return total + (account.status == ProviderStatus.ok ? 0 : 1);
        }),
        accounts: group,
        dailyCounts: dailyCounts,
      ),
    );
  }

  sections.sort(_compareSections);
  if (order == null) {
    return sections;
  }

  // Held so a poll that only moves spend cannot slide a card out from under a
  // finger; the ranking above decides again the moment a family's state moves.
  final held = order.hold([for (final section in sections) _orderKey(section)]);
  final position = {
    for (var index = 0; index < held.length; index++) held[index]: index,
  };
  sections.sort(
    (left, right) =>
        position[_orderKey(left)]!.compareTo(position[_orderKey(right)]!),
  );
  return sections;
}

/// What a held order is held against: the family, and the state it reports.
///
/// Spend is deliberately absent — it is the number this freezing exists to
/// absorb. Status is deliberately present: a family falling into error climbs
/// the poll it happens, rather than waiting for another family to appear.
String _orderKey(_ProviderDashboardSection section) {
  return '${section.provider} ${section.status.name}';
}

/// What needs action first, then what costs most, then a stable name.
int _compareSections(
  _ProviderDashboardSection left,
  _ProviderDashboardSection right,
) {
  final statusCmp = compareByStatus(left.status, right.status);
  if (statusCmp != 0) {
    return statusCmp;
  }
  final spentCmp = compareBySpend(left.spent, right.spent);
  if (spentCmp != 0) {
    return spentCmp;
  }
  // The provider key, not the label: a copy edit must not move a card.
  return left.provider.compareTo(right.provider);
}

/// This month's spend for a whole family, or `null` when its accounts report in
/// different currencies — the core refuses to add those, and so does the order.
Money? _monthSpend(List<ProviderSnapshot> group) {
  Money? total;
  for (final account in group) {
    final spent = account.month.spent;
    if (spent == null) {
      continue;
    }
    if (total == null) {
      total = spent;
      continue;
    }
    if (total.currency != spent.currency) {
      return null;
    }
    total = Money(
      minorUnits: total.minorUnits + spent.minorUnits,
      currency: total.currency,
    );
  }
  return total;
}

class _ProviderDashboardSections extends StatelessWidget {
  const _ProviderDashboardSections({
    required this.sections,
    required this.sectionKeys,
    required this.configuredBudgetPeriods,
    this.footer,
  });

  final List<_ProviderDashboardSection> sections;
  final Map<String, Set<String>>? configuredBudgetPeriods;

  /// Owned by the screen's state so a key survives rebuilds and stays a valid
  /// scroll target between the tap and the frame that answers it.
  final Map<String, GlobalKey> sectionKeys;
  final Widget? footer;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (index, section) in sections.indexed) ...[
          if (index > 0) const SizedBox(height: 20),
          KeyedSubtree(
            key: sectionKeys.putIfAbsent(section.provider, GlobalKey.new),
            child: _ProviderDashboardSectionView(
              section: section,
              configuredBudgetPeriods: configuredBudgetPeriods,
            ),
          ),
        ],
        if (footer case final footer?) ...[const SizedBox(height: 12), footer],
      ],
    );
  }
}

class _ProviderDashboardSectionView extends StatelessWidget {
  const _ProviderDashboardSectionView({
    required this.section,
    required this.configuredBudgetPeriods,
  });

  final _ProviderDashboardSection section;
  final Map<String, Set<String>>? configuredBudgetPeriods;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final configured = configuredBudgetPeriods;
    final chip = providerStatusChipColors(
      Theme.of(context).colorScheme,
      section.status,
    );
    // The existing accent registry names Anthropic's colour by its Claude key.
    final accent = providerFamilyColor(
      section.provider == ProviderFamily.anthropic.name
          ? 'claude'
          : section.provider,
    );
    final labels = section.accounts.map(_dashboardSourceLabel).toList();
    final sourceTitles = [
      for (final (index, label) in labels.indexed)
        label != section.providerLabel &&
                labels.where((candidate) => candidate == label).length == 1
            ? label
            : labels.length > 1
            ? '$label · Source ${index + 1}'
            : label,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Container(
              width: 3,
              height: 22,
              decoration: BoxDecoration(
                color: accent,
                borderRadius: BorderRadius.circular(2),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: Text(section.providerLabel, style: textTheme.titleMedium),
            ),
            // A rollup differs from a leaf in form: the card carries the glyph
            // that states a fact, the header carries how many facts are below.
            // The accent bar keeps naming the family, never the status.
            if (section.flagged > 0)
              Tooltip(
                message: section.status.label,
                triggerMode: TooltipTriggerMode.tap,
                child: Badge(
                  backgroundColor: chip.fill,
                  textColor: chip.ink,
                  label: Text('${section.flagged}'),
                ),
              ),
          ],
        ),
        for (final (index, account) in section.accounts.indexed) ...[
          const SizedBox(height: 12),
          _ProviderDashboardSourceView(
            account: account,
            dailyCount: section.dailyCounts[account],
            configuredBudgetPeriods:
                configured == null
                    ? null
                    : configured[account.connection] ?? const {},
            accent: accent,
            sourceTitle: sourceTitles[index],
            caption:
                sourceTitles[index] != section.providerLabel
                    ? sourceTitles[index]
                    : null,
          ),
        ],
      ],
    );
  }
}

/// Only catalog/provider copy is eligible: raw connection and account IDs stay
/// private, and a sibling's data never supplies a missing connection identity.
String _dashboardSourceLabel(ProviderSnapshot account) {
  final connection = account.connection == null ? null : account.source;
  if (connection != null) {
    if (connection.planProductLabel case final label?) return label;
    for (final metadata in providerConnectionCatalog()) {
      if (metadata.id == connection) {
        return metadata.sourceTitle;
      }
    }
  }
  return account.providerLabel;
}

bool _showsLegacyPurchasedGap(ProviderSnapshot account) {
  final declarations = PhoneLiveBindings.budgetDeclarations;
  if (!declarations.displaysLegacyReadings(account)) return false;
  // Keep the historical panel-level hint for unresolved Plan data.
  final inferred = ProviderConnectionId.fromSnapshot(account.provider, null);
  if (inferred != null) {
    return declarations
            .forSource(inferred.storageKey)
            ?.supportsPurchasedAllowances ??
        false;
  }
  return account.allowances.isNotEmpty &&
      ProviderConnectionId.usesLegacyIdentity(account.provider);
}

/// One account's reported Money and optional advisory caps, never Plan balances.
///
/// Rows are the periods its source declares, whether or not their spend is
/// currently known.
class _SourceExpenseBlock extends StatelessWidget {
  const _SourceExpenseBlock({
    required this.account,
    required this.title,
    required this.configuredBudgetPeriods,
  });

  final ProviderSnapshot account;
  final String title;
  final Set<String>? configuredBudgetPeriods;

  String? get _statusTooltip {
    final error = account.lastError;
    if (error == null) return null;
    final status = account.status;
    return switch ((status, error.code)) {
      (ProviderStatus.warning, 'reportingWorkLimit') ||
      (
        ProviderStatus.rateLimited,
        'reportingRateLimited',
      ) => '${status.label} · ${error.message}',
      (ProviderStatus.stale, 'reportingWorkLimit' || 'reportingRateLimited') =>
        '${status.label} · Previous report · ${error.message}',
      _ => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final declarations = PhoneLiveBindings.budgetDeclarations;
    final source = declarations.sourceKeyOf(account);
    final budgets = [
      for (final budget in [account.today, account.week, account.month])
        if (source != null && declarations.declares(source, budget.period))
          budget,
    ];
    final completedDays =
        source != null && declarations.countsCompletedDays(source);
    final cutoff = account.budgetCoverageEndExclusive;
    final coverage =
        cutoff != null && completedDays ? budgetCoverageText(cutoff) : null;
    final configured = configuredBudgetPeriods;
    Widget period(BudgetState budget, {required bool wide}) {
      final title = Text(budget.periodLabel, style: textTheme.titleSmall);
      final amount = Text(
        budget.spent?.label ?? 'No spend reported',
        style: textTheme.titleMedium,
        textAlign: wide ? TextAlign.start : TextAlign.end,
      );
      final capLabel =
          configured == null
              ? 'Unavailable'
              : budget.limit?.label ??
                  (configured.contains(budget.period)
                      ? 'Configured · Awaiting report'
                      : 'Not set');
      final cap = Text(
        'Local cap: $capLabel',
        style: textTheme.bodySmall,
        textAlign: wide ? TextAlign.start : TextAlign.end,
      );
      return KeyedSubtree(
        key: ValueKey('source-expense.${budget.period}'),
        child:
            wide
                ? Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [title, const SizedBox(height: 8), amount, cap],
                )
                : Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(flex: 2, child: title),
                    const SizedBox(width: 12),
                    Expanded(
                      flex: 3,
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.end,
                        children: [amount, cap],
                      ),
                    ),
                  ],
                ),
      );
    }

    return LayoutBuilder(
      builder: (context, constraints) {
        final wide = constraints.maxWidth >= 760;
        final periods = [
          for (final budget in budgets) period(budget, wide: wide),
        ];
        return Card(
          key: ValueKey('source-expenses.${account.accountId}'),
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Expanded(child: Text(title, style: textTheme.titleSmall)),
                    if (account.status != ProviderStatus.ok)
                      StatusPill(
                        status: account.status,
                        tooltip: _statusTooltip,
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                wide
                    ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        for (final (index, content) in periods.indexed) ...[
                          if (index > 0) const SizedBox(width: 12),
                          Expanded(child: content),
                        ],
                      ],
                    )
                    : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        for (final (index, content) in periods.indexed) ...[
                          if (index > 0) const SizedBox(height: 12),
                          content,
                        ],
                      ],
                    ),
                const SizedBox(height: 12),
                if (coverage != null)
                  Text(coverage, style: textTheme.bodySmall),
                if (account.lastSuccessfulSyncAt case final asOf?)
                  Tooltip(
                    message: formatUtc(asOf),
                    child: Text(
                      'As of ${formatLocal(asOf)}',
                      style: textTheme.bodySmall,
                    ),
                  )
                else
                  Text(
                    'Last successful report unavailable',
                    style: textTheme.bodySmall,
                  ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _ProviderDashboardSourceView extends StatelessWidget {
  const _ProviderDashboardSourceView({
    required this.account,
    required this.dailyCount,
    required this.configuredBudgetPeriods,
    required this.accent,
    required this.sourceTitle,
    required this.caption,
  });

  final ProviderSnapshot account;
  final _DailyCount? dailyCount;
  final Set<String>? configuredBudgetPeriods;
  final Color accent;
  final String sourceTitle;
  final String? caption;

  @override
  Widget build(BuildContext context) {
    final declarations = PhoneLiveBindings.budgetDeclarations;
    final source = declarations.forAccount(account);
    final legacy = declarations.displaysLegacyReadings(account);
    final showExpenses = source?.periods.isNotEmpty ?? false;
    final allowances = declarations.allowancesOf(account).toList();
    final monthlyUsage = source?.monthlyPurchasedAllowance;
    final purchased = allowances.where(
      (allowance) => allowance.source == AllowanceSource.purchased,
    );
    final showHistory =
        source?.supportsUsageHistory ?? (legacy && account.buckets.isNotEmpty);
    final showModels =
        source?.supportsModelBreakdown ??
        (legacy && account.modelBreakdown.isNotEmpty);
    final showDatedModels = source?.supportsDatedModelHistory ?? false;
    final coverage = account.usageCoverage;
    final showUsageMetrics = source?.supportsUsageBuckets ?? legacy;
    final showModelMetrics = source?.supportsUsageModelBreakdown ?? legacy;
    final showTokens = source?.supportsTokens ?? legacy;
    final showRequests = source?.supportsRequests ?? legacy;
    final cards = [
      if (source?.supportsPrepaidWallet == true)
        _PrepaidWalletCard(account: account),
      if (dailyCount case final count?)
        AllowanceSummaryCard(
          allowance: count.allowance,
          title: '$sourceTitle · ${count.allowance.label}',
          dailyCountStatus: count.status,
        )
      else if (source?.phoneDailyCountAllowanceId != null)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text('$sourceTitle · Daily counts unavailable.'),
          ),
        ),
      for (final allowance in allowances)
        AllowanceSummaryCard(
          allowance: allowance,
          title: '$sourceTitle · ${allowance.label}',
          monthlyExtraUsage: declarations.isMonthlyPurchasedAllowance(
            account,
            allowance,
          ),
          accent: switch ((account.provider, allowance.source, allowance.id)) {
            ('claude', AllowanceSource.plan, 'claude-seven-day-fable') =>
              familyClaudeFableColor,
            ('cursor', AllowanceSource.plan, 'cursor-plan-models') =>
              familyCursorOwnColor,
            (_, AllowanceSource.plan, _) =>
              sourceMetricAccent(account.source) ?? accent,
            _ => accent,
          },
        ),
      if (source?.supportsPlanAllowances == true &&
          !allowances.any(
            (allowance) => allowance.source == AllowanceSource.plan,
          ))
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text('$sourceTitle · Plan usage unavailable.'),
          ),
        ),
      if (monthlyUsage != null &&
          !purchased.any((allowance) => allowance.id == monthlyUsage.id))
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text(
              '$sourceTitle · ${monthlyUsage.label}: monthly data unavailable.',
            ),
          ),
        ),
      if (monthlyUsage == null &&
          source?.supportsPurchasedAllowances == true &&
          purchased.isEmpty)
        Card(
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Text('$sourceTitle · Purchased balance unavailable.'),
          ),
        ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!showExpenses && caption != null) ...[
          Text(caption!, style: Theme.of(context).textTheme.titleSmall),
          if (cards.isNotEmpty || showHistory || showModels || showDatedModels)
            const SizedBox(height: 8),
        ],
        if (showExpenses) ...[
          _SourceExpenseBlock(
            account: account,
            title: caption ?? '$sourceTitle · Expenses',
            configuredBudgetPeriods: configuredBudgetPeriods,
          ),
          if (cards.isNotEmpty) const SizedBox(height: 12),
        ],
        if (cards.isNotEmpty)
          LayoutBuilder(
            builder: (context, constraints) {
              if (constraints.maxWidth < 760) {
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final card in cards) ...[
                      card,
                      if (card != cards.last) const SizedBox(height: 12),
                    ],
                  ],
                );
              }

              return Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final card in cards) ...[
                    Expanded(child: card),
                    if (card != cards.last) const SizedBox(width: 12),
                  ],
                ],
              );
            },
          ),
        if (showHistory) ...[
          if (showExpenses || cards.isNotEmpty) const SizedBox(height: 12),
          UsageHistoryChart(
            buckets: account.buckets,
            coverage: coverage,
            title: '$sourceTitle · Usage history',
            accent: accent,
            showCost: source?.supportsBucketCost ?? legacy,
            showTokens: showUsageMetrics && showTokens,
            showRequests: showUsageMetrics && showRequests,
          ),
          if (coverage != null || showDatedModels)
            _UsageReportFreshness(account: account, showStatus: !showExpenses),
        ],
        if (showModels) ...[
          if (showExpenses || cards.isNotEmpty || showHistory)
            const SizedBox(height: 12),
          _SectionHeader(title: '$sourceTitle · Model usage'),
          const SizedBox(height: 8),
          _ModelUsagePanel(
            models: [
              for (final model in account.modelBreakdown)
                (
                  name: model.model,
                  cost: model.cost,
                  tokens: model.totalTokens,
                  requests: model.requests,
                ),
            ],
            accent: accent,
            showCost: source?.supportsCostModelBreakdown ?? legacy,
            showTokens: showModelMetrics && showTokens,
            showRequests: showModelMetrics && showRequests,
          ),
        ],
        if (showDatedModels) ...[
          const SizedBox(height: 12),
          _SectionHeader(title: '$sourceTitle · Model usage by day'),
          _DatedModelUsage(
            key: ValueKey((
              account.source,
              account.accountId,
              account.historyOwner,
            )),
            buckets: account.buckets,
            coverage: coverage,
            accent: accent,
            showTokens: showTokens,
            showRequests: showRequests,
          ),
        ],
        if (!showExpenses &&
            cards.isEmpty &&
            !showHistory &&
            !showModels &&
            !showDatedModels)
          Text(
            account.status == ProviderStatus.ok
                ? 'No usage details.'
                : account.status.label,
          ),
      ],
    );
  }
}

class _PrepaidWalletCard extends StatelessWidget {
  const _PrepaidWalletCard({required this.account});

  final ProviderSnapshot account;

  @override
  Widget build(BuildContext context) {
    final textTheme = Theme.of(context).textTheme;
    final balances =
        account.credits
            .map((credit) => credit.walletBalanceLabel)
            .whereType<String>()
            .toList();
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text('Prepaid wallet', style: textTheme.titleMedium),
                ),
                if (account.status != ProviderStatus.ok)
                  StatusPill(status: account.status),
              ],
            ),
            const SizedBox(height: 12),
            if (balances.isEmpty)
              const Text('Balance unavailable')
            else
              for (final balance in balances)
                Text(balance, style: textTheme.titleLarge),
            if (account.apiFundsAvailable case final available?) ...[
              const SizedBox(height: 8),
              Text(
                available
                    ? 'Funds available for API calls'
                    : 'Insufficient funds for API calls',
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _UsageReportFreshness extends StatelessWidget {
  const _UsageReportFreshness({
    required this.account,
    required this.showStatus,
  });

  final ProviderSnapshot account;
  final bool showStatus;

  @override
  Widget build(BuildContext context) {
    final at = account.lastSuccessfulSyncAt;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 4),
      child: Wrap(
        spacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (showStatus && account.status != ProviderStatus.ok)
            StatusPill(status: account.status),
          if (at == null)
            const Text('Last successful report unavailable')
          else
            Tooltip(
              message: formatUtc(at),
              child: Text(
                'As of ${formatLocal(at)}'
                '${account.status == ProviderStatus.stale ? ' · ${_age(at)} old' : ''}',
              ),
            ),
        ],
      ),
    );
  }

  static String _age(DateTime timestamp) {
    final age = DateTime.now().difference(timestamp);
    if (age.inDays >= 1) return '${age.inDays}d ${age.inHours % 24}h';
    if (age.inHours >= 1) return '${age.inHours}h ${age.inMinutes % 60}m';
    if (age.inMinutes >= 1) return '${age.inMinutes}m';
    return '<1m';
  }
}

class _DatedModelUsage extends StatefulWidget {
  const _DatedModelUsage({
    super.key,
    required this.buckets,
    required this.coverage,
    required this.accent,
    required this.showTokens,
    required this.showRequests,
  });

  final List<UsageBucket> buckets;
  final UsageCoverage? coverage;
  final Color accent;
  final bool showTokens;
  final bool showRequests;

  @override
  State<_DatedModelUsage> createState() => _DatedModelUsageState();
}

class _DatedModelUsageState extends State<_DatedModelUsage> {
  DateTime? _selectedDay;

  @override
  Widget build(BuildContext context) {
    final days =
        widget.coverage?.utcDays.toList().reversed.toList() ??
        const <DateTime>[];
    final day = days.contains(_selectedDay) ? _selectedDay : days.firstOrNull;
    final models = [
      for (final bucket in widget.buckets)
        if (bucket.model case final model? when bucket.startAt.toUtc() == day)
          (
            name: model,
            cost: null,
            tokens: bucket.totalTokens,
            requests: bucket.requests,
          ),
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DropdownButton<DateTime>(
          key: const ValueKey('model-usage-day'),
          isExpanded: true,
          value: day,
          hint: const Text('UTC day unavailable'),
          items: [
            for (final date in days)
              DropdownMenuItem(
                value: date,
                child: Text('${formatUtcDay(date)} UTC'),
              ),
          ],
          onChanged:
              days.isEmpty
                  ? null
                  : (value) => setState(() => _selectedDay = value),
        ),
        _ModelUsagePanel(
          models: models,
          accent: widget.accent,
          showCost: false,
          showTokens: widget.showTokens,
          showRequests: widget.showRequests,
          emptyLabel: 'Model data unavailable for this day',
        ),
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Text(title, style: Theme.of(context).textTheme.titleMedium);
  }
}

typedef _ModelReading =
    ({String name, Money? cost, int? tokens, int? requests});

class _ModelUsagePanel extends StatelessWidget {
  const _ModelUsagePanel({
    required this.models,
    required this.showCost,
    required this.showTokens,
    required this.showRequests,
    this.accent,
    this.emptyLabel = 'No model data',
  });

  final List<_ModelReading> models;
  final Color? accent;
  final bool showCost;
  final bool showTokens;
  final bool showRequests;
  final String emptyLabel;

  @override
  Widget build(BuildContext context) {
    if (models.isEmpty) {
      return Card(
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Text(emptyLabel),
        ),
      );
    }

    final maxRequests = models.fold<int>(
      0,
      (current, model) =>
          model.requests != null && model.requests! > current
              ? model.requests!
              : current,
    );

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            for (final (index, model) in models.indexed) ...[
              _ModelUsageRow(
                model: model,
                maxRequests: maxRequests,
                accent: accent,
                showCost: showCost,
                showTokens: showTokens,
                showRequests: showRequests,
              ),
              if (index < models.length - 1) const Divider(height: 24),
            ],
          ],
        ),
      ),
    );
  }
}

class _ModelUsageRow extends StatelessWidget {
  const _ModelUsageRow({
    required this.model,
    required this.maxRequests,
    required this.showCost,
    required this.showTokens,
    required this.showRequests,
    this.accent,
  });

  final _ModelReading model;
  final int maxRequests;
  final Color? accent;
  final bool showCost;
  final bool showTokens;
  final bool showRequests;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    final value =
        maxRequests == 0 || model.requests == null
            ? 0.0
            : model.requests! / maxRequests;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                model.name,
                style: Theme.of(context).textTheme.titleSmall,
              ),
            ),
            if (showCost && model.cost != null) Text(model.cost!.label),
          ],
        ),
        if (showRequests && model.requests != null) ...[
          const SizedBox(height: 10),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              minHeight: 8,
              value: value,
              color: accent ?? colors.primary,
              backgroundColor: colors.surfaceContainerHighest,
            ),
          ),
        ],
        if (showRequests || showTokens) ...[
          const SizedBox(height: 8),
          Wrap(
            spacing: 16,
            runSpacing: 4,
            children: [
              if (showRequests)
                Text(
                  '${formatCount(model.requests)} ${model.requests == 1 ? 'request' : 'requests'}',
                ),
              if (showTokens) Text('${formatCount(model.tokens)} tokens'),
            ],
          ),
        ],
      ],
    );
  }
}

class _AlertsPanel extends StatelessWidget {
  const _AlertsPanel({required this.alerts});

  final List<AlertSummary> alerts;

  @override
  Widget build(BuildContext context) {
    if (alerts.isEmpty) {
      return const _EmptyAlertsCard();
    }

    return Card(
      child: Column(
        children: [
          for (final alert in alerts)
            ListTile(
              leading: const Icon(Icons.warning_amber),
              title: Text(alert.message),
              subtitle: Text(alert.severity),
            ),
        ],
      ),
    );
  }
}

class _EmptyAlertsCard extends StatelessWidget {
  const _EmptyAlertsCard();

  @override
  Widget build(BuildContext context) {
    return Card(
      child: const Padding(
        padding: EdgeInsets.all(16),
        child: Row(
          children: [
            Icon(Icons.check_circle_outline),
            SizedBox(width: 12),
            Text('No alerts'),
          ],
        ),
      ),
    );
  }
}
