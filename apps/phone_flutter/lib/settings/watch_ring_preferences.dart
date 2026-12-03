import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../dashboard/dashboard_models.dart';
import '../dashboard/phone_live_bindings.dart';
import '../providers/budget_declarations.dart';
import '../providers/claude_plan_pause.dart';
import '../providers/provider_connection.dart';
import '../sync/credit_request_runway.dart';
import '../sync/selected_data_freshness.dart';

/// Maximum simultaneous rings on watch and watch-face surfaces.
const watchRingSlotCount = 3;
const watchRingSplitCount = 2;

/// Synthetic watch-ring slot: Claude plan windows collapse to the tightest one.
const claudePlanRingId = 'allowance.claude.plan';
const claudeFableRingId = 'allowance.claude.claude-seven-day-fable';
const codexPlanRingId = 'allowance.codex.plan';
const codexSparkRingId = 'allowance.codex.spark';

const _codexPlanLimits = [
  (
    id: codexPlanRingId,
    label: 'Codex plan',
    windows: ['codex-primary', 'codex-secondary'],
  ),
  (
    id: codexSparkRingId,
    label: 'Codex · Spark',
    windows: ['spark-primary', 'spark-secondary'],
  ),
];

/// Retired: for one build the two Cursor pools were a single catalog row. They
/// are picked separately again — a band is shared only when **both** are picked
/// (`WATCH_RING_DESIGN.md`, Split band) — so this id survives only to migrate a
/// selection stored under it.
const cursorPlanRingId = 'allowance.cursor.plan';

const cursorOwnPoolId = 'allowance.cursor.cursor-plan-models';
const cursorOtherPoolId = 'allowance.cursor.cursor-plan-other';

/// Disjoint pairs in fixed inner/outer order, with meaningful band titles.
const _splitBands = [
  (
    innerId: cursorOwnPoolId,
    outerId: cursorOtherPoolId,
    bandLabel: 'Cursor plan',
  ),
  (
    innerId: codexPlanRingId,
    outerId: codexSparkRingId,
    bandLabel: 'Codex plan',
  ),
  (
    innerId: claudePlanRingId,
    outerId: claudeFableRingId,
    bandLabel: 'Claude / Fable',
  ),
];

/// Claude plan window allowance ids, tie-break order (shorter / primary first).
const _claudePlanWindowIds = <String>[
  'claude-five-hour',
  'claude-seven-day',
  'claude-seven-day-opus',
  'claude-seven-day-sonnet',
];

/// Former ring-catalog ids for purchased meters (no longer selectable).
const _retiredPurchasedRingIds = <String>{
  'allowance.claude.claude-extra-usage',
  'allowance.cursor.cursor-on-demand',
  'allowance.codex.codex-purchased-credits',
};

/// Former ring-catalog ids for the summed budgets, now keyed by connection.
const retiredBudgetRingIds = <String>{
  'budget.today',
  'budget.week',
  'budget.month',
};

/// One selectable percent metric for a watch ring.
final class WatchRingMetric {
  const WatchRingMetric({
    required this.id,
    required this.label,
    required this.usedPercent,
    required this.status,
    this.spent,
    this.limit,
    this.unavailableReason,
    this.account,
    this.allowance,
    this.coverage,
  });

  final String id;

  /// Watch payload / Glance metric label (`5h`, `Weekly plan`, …).
  final String label;

  /// Consumed capacity 0–100 from the provider (Watch/WFF arcs use remaining).
  final double? usedPercent;
  final ProviderStatus status;

  /// Exact snapshot owner, including its connection and retained-data status.
  /// Placeholder catalog entries have no owning account.
  final ProviderSnapshot? account;

  /// The exact eligible reading for an expanded allowance metric.
  final AllowanceState? allowance;

  SurfaceDataContributor? get contributor {
    final owner = account;
    return owner == null ? null : (account: owner, status: status);
  }

  /// Money behind a budget ring — the face strip reads it instead of a percent.
  /// Allowance rings leave both null: a plan window has no price.
  final Money? spent;
  final Money? limit;

  /// Why this metric cannot be added or sent as a watch ring.
  final String? unavailableReason;

  /// Last UTC day a completed-days budget counted, for in-app subtitles only.
  final String? coverage;

  bool get isAvailable =>
      usedPercent != null &&
      usedPercent!.isFinite &&
      usedPercent! >= 0 &&
      unavailableReason == null;

  String? get _planTitle => switch (id) {
    claudePlanRingId => 'Claude plan',
    claudeFableRingId => 'Claude · Fable',
    codexPlanRingId => 'Codex plan',
    codexSparkRingId => 'Codex · Spark',
    _ => null,
  };

  /// Catalog checkbox title, qualified so that same-named windows stay apart.
  /// Collapsed plan slots keep stable titles as their tightest window changes.
  String get catalogTitle {
    if (_planTitle case final title?) {
      return title;
    }
    if (sourcePlanAllowanceFromRingId(id) case final selection?) {
      final source = selection.source;
      final title =
          source.planProductLabel ?? providerDisplayLabel(source.wireProvider);
      return '$title · $label';
    }
    final connection = connectionFromBudgetRingId(id);
    if (connection != null) {
      // The family alone cannot tell two connections of one provider apart,
      // and the label is only the period (`Anthropic platform · Month`).
      return '${providerFamilyLabel(connection.provider)} '
          '${connectionKindLabel(connection.kind)} · $label';
    }
    final provider = providerFromRingId(id);
    if (provider == null) {
      return label;
    }
    final family = providerDisplayLabel(provider);
    // A few pool names already open with the family (`Cursor Models`).
    return label.split(' ').first == family ? label : '$family · $label';
  }

  /// Catalog checkbox subtitle.
  String get catalogSubtitle => withCoverage(_catalogSubtitle);

  String get _catalogSubtitle {
    final reason = unavailableReason;
    if (reason != null) {
      return reason;
    }
    final remaining = remainingPercent;
    if (remaining == null) {
      return status.label;
    }
    final left = '${remaining.round()}% left · ${status.label}';
    return _planTitle != null ? '$label · $left' : left;
  }

  /// [subtitle] followed by the [coverage] end, when this budget has one; a
  /// sentence-style reason gets the end as its own sentence.
  String withCoverage(String subtitle) => switch (coverage) {
    null => subtitle,
    final end when subtitle.endsWith('.') => '$subtitle $end.',
    final end => '$subtitle · $end',
  };

  /// Remaining capacity for display — matches Wear/WFF remaining arcs.
  double? get remainingPercent {
    final used = usedPercent;
    if (used == null) {
      return null;
    }
    return (100.0 - used).clamp(0.0, 100.0);
  }
}

/// Ordered Watchface choices; invalid saved combinations remain removable.
///
/// `selectedIds == null` means unset → use the default available metrics.
/// An empty list means the user chose zero rings.
final class WatchRingPreferences {
  const WatchRingPreferences({this.selectedIds});

  final List<String>? selectedIds;

  bool get usesDefaults => selectedIds == null;

  /// Legacy getter name; migration never trims explicit choices for capacity.
  List<String> get clampedIds => migratedIds;

  List<String> get migratedIds =>
      migrateWatchRingSelectedIds(selectedIds ?? const <String>[]);
}

/// Storage → prefs, reading an all-retired selection as unset.
///
/// An empty *stored* list is a real choice ("no rings"); a list that migration
/// empties is not — those ids no longer exist, so defaults apply again rather
/// than leaving the watch blank until the user re-picks.
WatchRingPreferences watchRingPreferencesFromStoredIds(List<String> ids) {
  final migrated = migrateWatchRingSelectedIds(ids);
  if (ids.isNotEmpty && migrated.isEmpty) {
    return const WatchRingPreferences();
  }
  return WatchRingPreferences(selectedIds: migrated);
}

String? _claudePlanWindowGlanceLabel(String allowanceId) {
  return switch (allowanceId) {
    'claude-five-hour' => '5h',
    'claude-seven-day' => 'Weekly',
    'claude-seven-day-opus' => 'Opus weekly',
    'claude-seven-day-sonnet' => 'Sonnet weekly',
    _ => null,
  };
}

bool _isClaudePlanWindowAllowanceId(String allowanceId) {
  return _claudePlanWindowIds.contains(allowanceId);
}

bool _isClaudePlanWindowRingId(String ringId) {
  const prefix = 'allowance.claude.';
  if (!ringId.startsWith(prefix)) {
    return false;
  }
  return _isClaudePlanWindowAllowanceId(ringId.substring(prefix.length));
}

/// Expanded Claude plan window ring ids for phone-widget prefs migration.
final claudePlanWindowRingIds = [
  for (final id in _claudePlanWindowIds) 'allowance.claude.$id',
];

/// Coalesce legacy window ids into their per-limit ring ids, drop the retired
/// summed budget ids, and optionally drop retired purchased-meter ring ids
/// (Watchface only).
List<String> migrateWatchRingSelectedIds(
  List<String> ids, {
  bool dropPurchased = true,
}) {
  final out = <String>[];
  void add(String id) {
    if (!out.contains(id)) out.add(id);
  }

  for (final id in ids) {
    // No successor to pick: which connection the sum stood for is unknown.
    if (retiredBudgetRingIds.contains(id) ||
        (dropPurchased && _retiredPurchasedRingIds.contains(id))) {
      continue;
    }
    if (id == claudePlanRingId || _isClaudePlanWindowRingId(id)) {
      add(claudePlanRingId);
    } else if (id == cursorPlanRingId) {
      add(cursorOwnPoolId);
      add(cursorOtherPoolId);
    } else {
      final limit =
          _codexPlanLimits
              .where(
                (limit) => limit.windows.any(
                  (window) => id == 'allowance.codex.$window',
                ),
              )
              .firstOrNull;
      add(limit?.id ?? id);
    }
  }
  return out.toList(growable: false);
}

/// Collapses Claude plan windows into one ring (tightest remaining).
///
/// Exhausted windows remain eligible: a blocked window cannot be bypassed by
/// showing a less-used window from the same plan.
WatchRingMetric? collapseClaudePlanRing(
  Iterable<AllowanceState> allowances, {
  ProviderSnapshot? account,
}) {
  return _collapsePlanRing(
    allowances,
    id: claudePlanRingId,
    account: account,
    title: 'Claude plan',
    windowIds: _claudePlanWindowIds,
    labelFor:
        (window) => _claudePlanWindowGlanceLabel(window.id) ?? window.label,
  );
}

/// Collapse each Codex limit independently; neither can hide the other.
List<WatchRingMetric> collapseCodexPlanRings(
  Iterable<AllowanceState> allowances, {
  ProviderSnapshot? account,
}) {
  return [
    for (final limit in _codexPlanLimits)
      if (_collapsePlanRing(
            allowances,
            id: limit.id,
            account: account,
            title: limit.label,
            windowIds: limit.windows,
          )
          case final ring?)
        ring,
  ];
}

WatchRingMetric? _collapsePlanRing(
  Iterable<AllowanceState> allowances, {
  required String id,
  required String title,
  required List<String> windowIds,
  ProviderSnapshot? account,
  String Function(AllowanceState)? labelFor,
}) {
  final windows = [
    for (final allowance in allowances)
      if (allowance.source == AllowanceSource.plan &&
          windowIds.contains(allowance.id))
        allowance,
  ];
  if (windows.isEmpty) return null;
  final withPercent =
      windows
          .where(
            (window) =>
                window.usedPercent != null &&
                window.usedPercent!.isFinite &&
                window.usedPercent! >= 0,
          )
          .toList();
  if (withPercent.isEmpty) {
    return WatchRingMetric(
      id: id,
      label: title,
      usedPercent: null,
      status: windows.first.status,
      account: account,
      unavailableReason: 'This allowance has no percentage to show.',
    );
  }
  withPercent.sort((a, b) => _comparePlanWindows(a, b, windowIds));
  final winner = withPercent.first;
  return WatchRingMetric(
    id: id,
    label: labelFor?.call(winner) ?? winner.label,
    usedPercent: winner.usedPercent,
    status: winner.status,
    account: account,
  );
}

int _comparePlanWindows(
  AllowanceState a,
  AllowanceState b,
  List<String> priority,
) {
  final usedCmp = b.usedPercent!.compareTo(a.usedPercent!);
  return usedCmp != 0
      ? usedCmp
      : priority.indexOf(a.id).compareTo(priority.indexOf(b.id));
}

/// Builds the catalog of ring metrics from the current dashboard snapshot.
///
/// Purchased meters (Extra usage, on-demand, Codex credits) are excluded by
/// default — they stay on phone cards / the Widget tab, not Wear rings.
///
/// [collapseClaudePlan] and [collapseCodexPlan] collapse plan windows for Watch/WFF.
/// The phone widget disables both so each window remains selectable.
/// [reportingOutcomes] also describes cold failures without a dashboard snapshot.
/// Budget rows are exactly the periods each source declares in
/// [budgetDeclarations], whether or not their spend is currently known.
List<WatchRingMetric> watchRingCatalog(
  DashboardSnapshot? snapshot, {
  Iterable<ConnectionReportingOutcome> reportingOutcomes = const [],
  bool includePurchased = false,
  bool collapseClaudePlan = true,
  bool collapseCodexPlan = true,
  bool localCapsAvailable = true,
  bool claudePlanPaused = claudePlanPausedInBuild,
  BudgetDeclarations? budgetDeclarations,
}) {
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  final accounts = snapshot?.accounts ?? const <ProviderSnapshot>[];
  final metrics = <WatchRingMetric>[];
  for (final account in accounts) {
    if (account.provider == 'mock') {
      continue;
    }
    final allowances = declarations.allowancesOf(account);
    if (account.provider == 'claude' && collapseClaudePlan) {
      final collapsed = collapseClaudePlanRing(allowances, account: account);
      if (collapsed != null) {
        metrics.add(collapsed);
      }
      for (final allowance in allowances) {
        if (allowance.source == AllowanceSource.plan &&
            allowance.id == 'claude-seven-day-fable') {
          metrics.add(_allowanceMetric(account, allowance));
        }
      }
      if (includePurchased) {
        for (final allowance in allowances) {
          if (allowance.source == AllowanceSource.purchased) {
            metrics.add(_allowanceMetric(account, allowance));
          }
        }
      }
      continue;
    }
    if (account.provider == 'codex' && collapseCodexPlan) {
      metrics.addAll(collapseCodexPlanRings(allowances, account: account));
    }
    for (final allowance in allowances) {
      if (account.provider == 'codex' &&
          collapseCodexPlan &&
          allowance.source == AllowanceSource.plan &&
          _codexPlanLimits.any(
            (limit) => limit.windows.contains(allowance.id),
          )) {
        continue;
      }
      if (allowance.source == AllowanceSource.purchased && !includePurchased) {
        continue;
      }
      metrics.add(_allowanceMetric(account, allowance));
    }
  }

  // Budgets last: a plan window always carries a percentage, while a budget
  // ring waits for a limit, and unset Watchface defaults take the first slots.
  final accountSources = <String>{};
  for (final account in accounts) {
    if (account.provider == 'mock') {
      continue;
    }
    final source = declarations.sourceKeyOf(account);
    if (source == null) {
      continue;
    }
    accountSources.add(source);
    metrics.addAll(
      _connectionBudgetMetrics(
        account,
        source,
        declarations,
        localCapsAvailable,
      ),
    );
  }
  // A cold reporting failure can have neither an account nor a dashboard snapshot.
  final outcomes = [...?snapshot?.reportingOutcomes, ...reportingOutcomes];
  for (final connection in providerConnectionCatalog()) {
    final source = connection.id.storageKey;
    if (!accountSources.contains(source) &&
        outcomes.any((outcome) => outcome.connection == connection.id)) {
      for (final period in declarations.periodsOf(source)) {
        metrics.add(
          _budgetMetric(
            source,
            BudgetState.unknownPeriod(period),
            localCapsAvailable: localCapsAvailable,
          ),
        );
      }
    }
  }

  return [
    for (final metric in metrics)
      if (!_isPausedRing(metric.id, claudePlanPaused)) metric,
  ];
}

/// Saved Claude plan choices stay saved but occupy no band while the build
/// pauses Claude plan; they render nothing until the pause ends.
bool _isPausedRing(String id, bool claudePlanPaused) =>
    claudePlanPaused && providerFromRingId(id) == 'claude';

/// Saved budgets for periods their source does not declare stay saved the
/// same way: they use no band and are not published until declared again.
Set<String> _effectiveRingIds(
  Iterable<String> ids,
  bool claudePlanPaused,
  BudgetDeclarations? budgetDeclarations,
  DashboardSnapshot? snapshot,
) {
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  return {
    for (final id in ids)
      if (!_isPausedRing(id, claudePlanPaused) &&
          !isUndeclaredBudgetRing(id, budgetDeclarations: declarations) &&
          !isUnsupportedAllowanceSelection(
            id,
            snapshot: snapshot,
            declarations: declarations,
            collapsePlanWindows: true,
          ))
        id,
  };
}

/// Whether [id] is a `budget.<source>.<period>` ring for a period its source
/// does not declare, including a source no connection names any longer.
bool isUndeclaredBudgetRing(
  String id, {
  BudgetDeclarations? budgetDeclarations,
}) {
  const prefix = 'budget.';
  final period = id.lastIndexOf('.');
  if (!id.startsWith(prefix) || period < prefix.length) {
    return false;
  }
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  return !declarations.declares(
    id.substring(prefix.length, period),
    id.substring(period + 1),
  );
}

int _selectedPairCount(Set<String> selected) =>
    _splitBands
        .where(
          (band) =>
              selected.contains(band.innerId) &&
              selected.contains(band.outerId),
        )
        .length;

/// What a selection costs in ring slots: **bands**, not pools. Both halves of a
/// configured pair share one band, so they cost one slot; either alone is an
/// ordinary ring (`WATCH_RING_DESIGN.md`, Split band).
///
/// Shared by the Watchface picker, Settings sync and Wear publication.
int watchRingSlotCost(
  Iterable<String> ids, {
  bool claudePlanPaused = claudePlanPausedInBuild,
  BudgetDeclarations? budgetDeclarations,
  DashboardSnapshot? snapshot,
}) {
  final selected = _effectiveRingIds(
    ids,
    claudePlanPaused,
    budgetDeclarations,
    snapshot,
  );
  return selected.length - _selectedPairCount(selected);
}

/// Selection constraints are independent of whether a metric currently has data.
String? watchRingCapacityReason(
  Iterable<String> ids, {
  int maxSlots = watchRingSlotCount,
  bool claudePlanPaused = claudePlanPausedInBuild,
  BudgetDeclarations? budgetDeclarations,
  DashboardSnapshot? snapshot,
}) {
  final selected = _effectiveRingIds(
    ids,
    claudePlanPaused,
    budgetDeclarations,
    snapshot,
  );
  return _capacityReason(selected, maxSlots);
}

String? _capacityReason(Set<String> selected, int maxSlots) {
  final splits = _selectedPairCount(selected);
  if (selected.length - splits > maxSlots) {
    return 'Only $maxSlots bands can be shown. Deselect a metric from another band.';
  }
  if (splits > watchRingSplitCount) {
    return 'Only two paired bands can be shown. Deselect one metric from another pair.';
  }
  return null;
}

/// Greedy defaults only: keep catalogue order while both capacity limits fit.
///
/// Skips what does not fit rather than stopping at it: the second pool of a pair
/// costs nothing once the first is in, and it may sit behind a ring that no
/// longer fits — stopping there would split the pair and hand the watch a half.
List<String> _withinSlotBudget(Iterable<String> ids) {
  final out = <String>[];
  for (final id in ids) {
    if (!out.contains(id) &&
        _capacityReason({...out, id}, watchRingSlotCount) == null) {
      out.add(id);
    }
  }
  return out;
}

/// Active watch choices, or the available defaults when there is no stored choice.
///
/// Unsupported choices remain saved and can return when eligibility returns.
List<String> watchRingSelectionIds(
  DashboardSnapshot? snapshot,
  WatchRingPreferences preferences, {
  bool claudePlanPaused = claudePlanPausedInBuild,
  BudgetDeclarations? budgetDeclarations,
}) {
  if (!preferences.usesDefaults) {
    final declarations =
        budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
    return [
      for (final id in preferences.migratedIds)
        if (!isUndeclaredBudgetRing(id, budgetDeclarations: declarations) &&
            !isUnsupportedAllowanceSelection(
              id,
              snapshot: snapshot,
              declarations: declarations,
              collapsePlanWindows: true,
            ))
          id,
    ];
  }
  if (snapshot == null) return const [];
  return _withinSlotBudget([
    for (final metric in watchRingCatalog(
      snapshot,
      claudePlanPaused: claudePlanPaused,
      budgetDeclarations: budgetDeclarations,
    ))
      if (metric.isAvailable) metric.id,
  ]).toList(growable: false);
}

/// Whether the established owner of a saved allowance lacks support for it.
///
/// Source-qualified IDs use the source's declaration and reported Plan
/// inventory. For legacy IDs, matching readings take precedence over the
/// canonical or currently bound Plan owner.
bool isUnsupportedAllowanceSelection(
  String id, {
  DashboardSnapshot? snapshot,
  required BudgetDeclarations declarations,
  bool collapsePlanWindows = false,
}) {
  final accounts = snapshot?.accounts ?? const <ProviderSnapshot>[];
  if (sourcePlanAllowanceFromRingId(id) case final selection?) {
    final declaration = declarations.forSource(selection.source.storageKey);
    if (declaration?.supportsAllowance(
          AllowanceSource.plan,
          selection.windowId,
        ) !=
        true) {
      return true;
    }

    // These adapters report every eligible window, even without a percentage.
    // Without a successful Plan report, absence gives no entitlement evidence.
    var hasInventory = false;
    for (final account in accounts) {
      if (account.source != selection.source) continue;
      for (final window in declarations.allowancesOf(account)) {
        if (window.source != AllowanceSource.plan) continue;
        if (window.id == selection.windowId) return false;
        hasInventory |= account.lastSuccessfulSyncAt != null;
      }
    }
    return hasInventory;
  }
  final provider = providerFromRingId(id);
  if (provider == null) return false;
  var unsupported = false;
  for (final account in accounts) {
    if (account.provider != provider) continue;
    final declaration = declarations.forAccount(account);
    for (final allowance in account.allowances) {
      if (collapsePlanWindows && allowance.source != AllowanceSource.plan) {
        continue;
      }
      final reportedId = 'allowance.$provider.${allowance.id}';
      if (reportedId != id &&
          !(collapsePlanWindows &&
              migrateWatchRingSelectedIds([reportedId]).contains(id))) {
        continue;
      }
      if (declaration?.supportsAllowance(allowance.source, allowance.id) ==
              true ||
          declarations.displaysLegacyReadings(account)) {
        return false;
      }
      unsupported = true;
    }
  }
  final purchased = _retiredPurchasedRingIds.contains(id);
  final codexLimit =
      _codexPlanLimits.where((limit) => limit.id == id).firstOrNull;
  final windowId = id.substring('allowance.$provider.'.length);
  final canonicalIds = switch (id) {
    claudePlanRingId => _claudePlanWindowIds,
    cursorPlanRingId => const ['cursor-plan-models', 'cursor-plan-other'],
    _ when codexLimit != null => codexLimit.windows,
    _
        when purchased ||
            id == claudeFableRingId ||
            _isClaudePlanWindowRingId(id) ||
            id == cursorOwnPoolId ||
            id == cursorOtherPoolId ||
            id == 'allowance.cursor.cursor-plan' ||
            _codexPlanLimits.any(
              (limit) => limit.windows.any(
                (window) => id == 'allowance.codex.$window',
              ),
            ) =>
      [windowId],
    _ => const <String>[],
  };
  final owner = declarations.legacyPlanSource(provider);
  if (canonicalIds.isNotEmpty && owner != null) {
    final declaration = declarations.forSource(owner.storageKey);
    final kind = purchased ? AllowanceSource.purchased : AllowanceSource.plan;
    return !canonicalIds.any(
      (window) => declaration?.supportsAllowance(kind, window) == true,
    );
  }
  if (!unsupported &&
      owner != null &&
      accounts.any((account) => account.source == owner)) {
    final declaration = declarations.forSource(owner.storageKey);
    // Expanded legacy IDs omit the kind. Widget can display either kind.
    return declaration?.supportsAllowance(AllowanceSource.plan, windowId) !=
            true &&
        (collapsePlanWindows ||
            declaration?.supportsAllowance(
                  AllowanceSource.purchased,
                  windowId,
                ) !=
                true);
  }
  return unsupported;
}

/// Resolves rings for the watch payload: only available percent metrics.
///
/// Order follows Watchface selection (or catalog defaults). Use
/// [orderWatchRingsForSurface] before sending to Wear/WFF.
List<WatchRingMetric> resolveWatchRings(
  DashboardSnapshot snapshot,
  WatchRingPreferences preferences, {
  bool claudePlanPaused = claudePlanPausedInBuild,
  BudgetDeclarations? budgetDeclarations,
}) {
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  final catalog = {
    for (final metric in watchRingCatalog(
      snapshot,
      claudePlanPaused: claudePlanPaused,
      budgetDeclarations: declarations,
    ))
      metric.id: metric,
  };
  return [
    for (final id in watchRingSelectionIds(
      snapshot,
      preferences,
      claudePlanPaused: claudePlanPaused,
      budgetDeclarations: declarations,
    ))
      if (catalog[id] case final metric? when metric.isAvailable) metric,
  ];
}

/// Packs configured pairs into one entry, with the outer half in its `split`.
///
/// The pair keeps the place of its **tighter** half, which is where the surface
/// order already put it. Inside the entry, the table fixes inner/outer order
/// because that side is a name, not a rank (`WATCH_RING_DESIGN.md`, Split band).
List<(WatchRingMetric, WatchRingMetric?)> pairWatchRings(
  List<WatchRingMetric> rings,
) {
  var bands = <(WatchRingMetric, WatchRingMetric?)>[
    for (final ring in rings) (ring, null),
  ];
  for (final definition in _splitBands) {
    final inner =
        rings.where((ring) => ring.id == definition.innerId).firstOrNull;
    final outer =
        rings.where((ring) => ring.id == definition.outerId).firstOrNull;
    if (inner == null || outer == null) {
      continue;
    }
    final tighter = rings.indexOf(inner) < rings.indexOf(outer) ? inner : outer;
    bands = [
      for (final band in bands)
        if (band.$1.id == tighter.id)
          (inner, outer)
        else if (band.$1.id != inner.id && band.$1.id != outer.id)
          band,
    ];
  }
  return bands;
}

/// Display order for Wear/WFF/Glance: known layers, tightest remaining first.
///
/// Payload index 0 = critical limit. Face maps that to the **innermost** ring and the
/// strip nearest the center; Glance keeps the same order top-first.
///
/// Sort: plan `usedPercent` descending, then credit request-runway ascending
/// (internal cost estimates; never shown as requests), then stable ring id.
List<WatchRingMetric> orderWatchRingsForSurface(
  List<WatchRingMetric> rings, {
  DashboardSnapshot? snapshot,
  BudgetDeclarations? budgetDeclarations,
}) {
  final available = [
    for (final ring in rings)
      if (ring.isAvailable) ring,
  ];
  final runways = <String, double?>{};
  if (snapshot != null) {
    for (final ring in available) {
      final provider = providerFromRingId(ring.id);
      if (provider == null) {
        continue;
      }
      runways.putIfAbsent(
        provider,
        () => creditRequestRunwayForProvider(
          snapshot,
          provider,
          budgetDeclarations: budgetDeclarations,
        ),
      );
    }
  }
  available.sort((a, b) {
    final usedCmp = (b.usedPercent ?? 0).compareTo(a.usedPercent ?? 0);
    if (usedCmp != 0) {
      return usedCmp;
    }
    final providerA = providerFromRingId(a.id);
    final providerB = providerFromRingId(b.id);
    final runwayA = providerA == null ? null : runways[providerA];
    final runwayB = providerB == null ? null : runways[providerB];
    // Missing / unlimited → +∞ (no secondary tightness pressure).
    if (runwayA != null || runwayB != null) {
      final runwayCmp = (runwayA ?? double.infinity).compareTo(
        runwayB ?? double.infinity,
      );
      if (runwayCmp != 0) {
        return runwayCmp;
      }
    }
    return a.id.compareTo(b.id);
  });
  // Ordering cannot repair an invalid saved choice by silently dropping a half.
  return available;
}

/// Short subtitle for Watchface preview and Settings diagnostics.
///
/// Counts **bands**, not pools: a pair travels as one payload entry and costs
/// one slot, so it is named once using the table's band label.
String watchRingPayloadSubtitle(
  DashboardSnapshot snapshot,
  WatchRingPreferences ringPreferences, {
  bool claudePlanPaused = claudePlanPausedInBuild,
  BudgetDeclarations? budgetDeclarations,
}) {
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  final selectedIds = watchRingSelectionIds(
    snapshot,
    ringPreferences,
    claudePlanPaused: claudePlanPaused,
    budgetDeclarations: declarations,
  );
  final capacityReason = watchRingCapacityReason(
    selectedIds,
    claudePlanPaused: claudePlanPaused,
    budgetDeclarations: declarations,
    snapshot: snapshot,
  );
  if (capacityReason != null) {
    return 'Watch updates paused · correct ring choices to resume';
  }
  final bands = pairWatchRings(
    orderWatchRingsForSurface(
      resolveWatchRings(
        snapshot,
        ringPreferences,
        claudePlanPaused: claudePlanPaused,
        budgetDeclarations: declarations,
      ),
      snapshot: snapshot,
      budgetDeclarations: declarations,
    ),
  );
  if (bands.isEmpty) {
    return selectedIds.isEmpty
        ? 'No rings selected'
        : 'Selected ring data unavailable';
  }
  if (bands.length == 1) {
    final (ring, split) = bands.single;
    // A band speaks with its tighter half, the way the face ranks it.
    final tightest =
        split == null || ring.remainingPercent! <= split.remainingPercent!
            ? ring
            : split;
    final title = _watchRingBandTitle(ring, split);
    return '$title ${tightest.remainingPercent!.round()}% left';
  }
  final titles = [
    for (final (ring, split) in bands) _watchRingBandTitle(ring, split),
  ];
  return '${bands.length} rings · ${titles.join(', ')}';
}

String _watchRingBandTitle(WatchRingMetric ring, WatchRingMetric? split) {
  if (split == null) {
    return ring.catalogTitle;
  }
  return _splitBands
      .firstWhere((band) => band.innerId == ring.id && band.outerId == split.id)
      .bandLabel;
}

/// Decodes the source and exact window ID. Adapter declarations govern eligibility.
({ProviderConnectionId source, String windowId})? sourcePlanAllowanceFromRingId(
  String id,
) {
  if (!id.startsWith('allowance.')) return null;
  for (final source in ProviderConnectionId.values) {
    if (!_usesSourcePlanRingId(source)) continue;
    final prefix = 'allowance.${source.storageKey}.';
    if (id.startsWith(prefix) && id.length > prefix.length) {
      return (source: source, windowId: id.substring(prefix.length));
    }
  }
  return null;
}

bool _usesSourcePlanRingId(ProviderConnectionId source) =>
    source.kind == ConnectionKind.plan &&
    !ProviderConnectionId.usesLegacyIdentity(source.wireProvider);

/// Wire provider of a source-owned or legacy allowance.
String? providerFromRingId(String ringId) {
  if (sourcePlanAllowanceFromRingId(ringId) case final selection?) {
    return selection.source.wireProvider;
  }
  if (!ringId.startsWith('allowance.')) {
    return null;
  }
  final parts = ringId.split('.');
  if (parts.length < 3) {
    return null;
  }
  return parts[1];
}

WatchRingMetric _allowanceMetric(
  ProviderSnapshot account,
  AllowanceState allowance,
) {
  final percent = allowance.usedPercent;
  final source = account.source;
  final owner =
      allowance.source == AllowanceSource.plan &&
              source != null &&
              _usesSourcePlanRingId(source)
          ? source.storageKey
          : account.provider;
  return WatchRingMetric(
    id: 'allowance.$owner.${allowance.id}',
    label: allowance.label,
    usedPercent: percent,
    status: allowance.status,
    account: account,
    allowance: allowance,
    unavailableReason:
        percent == null ? 'This allowance has no percentage to show.' : null,
  );
}

/// Declared reporting periods stay visible even when their spend is unavailable.
///
/// Reported spend is what makes a ceiling meaningful — subscription plans
/// declare none, and a source may declare only some periods.
List<WatchRingMetric> _connectionBudgetMetrics(
  ProviderSnapshot account,
  String source,
  BudgetDeclarations declarations,
  bool localCapsAvailable,
) {
  final cutoff = account.budgetCoverageEndExclusive;
  final coverage =
      cutoff != null && declarations.countsCompletedDays(source)
          ? budgetCoverageText(cutoff)
          : null;
  return [
    for (final budget in [account.today, account.week, account.month])
      if (declarations.declares(source, budget.period))
        _budgetMetric(
          source,
          budget,
          account: account,
          coverage: coverage,
          localCapsAvailable: localCapsAvailable,
        ),
  ];
}

WatchRingMetric _budgetMetric(
  String connection,
  BudgetState budget, {
  ProviderSnapshot? account,
  String? coverage,
  required bool localCapsAvailable,
}) {
  final spent = budget.spent;
  final limit = localCapsAvailable ? budget.limit : null;
  final String? unavailableReason;
  if (!localCapsAvailable) {
    unavailableReason = 'Local cap unavailable.';
  } else if (spent == null) {
    unavailableReason = 'Reported spend is unavailable for this period.';
  } else if (limit == null) {
    unavailableReason =
        'Set this period’s limit under Providers · Budget limits.';
  } else if (limit.minorUnits <= 0 || limit.currency != spent.currency) {
    unavailableReason =
        'Set a positive limit in ${spent.currency} under Providers · Budget limits.';
  } else if (budget.usedPercent == null) {
    unavailableReason = 'This budget has no percentage to show.';
  } else {
    unavailableReason = null;
  }
  final percent = unavailableReason == null ? budget.usedPercent : null;
  return WatchRingMetric(
    id: 'budget.$connection.${budget.period}',
    label: budget.periodLabel,
    usedPercent: percent,
    status: budget.status,
    account: account,
    spent: budget.spent,
    limit: limit,
    unavailableReason: unavailableReason,
    coverage: coverage,
  );
}

/// Connection of a `budget.<connection>.<period>` ring, or null for other ids.
ProviderConnectionId? connectionFromBudgetRingId(String ringId) {
  const prefix = 'budget.';
  if (!ringId.startsWith(prefix)) {
    return null;
  }
  final key = ringId.substring(prefix.length);
  final period = key.lastIndexOf('.');
  if (period < 0) {
    return null;
  }
  return ProviderConnectionId.fromStorageKey(key.substring(0, period));
}

abstract interface class WatchRingPreferenceStore {
  Future<WatchRingPreferences> read();

  Future<void> write(WatchRingPreferences value);
}

final class SecureWatchRingPreferenceStore implements WatchRingPreferenceStore {
  SecureWatchRingPreferenceStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const _key = 'wardpulse.watch.ringIds';

  final FlutterSecureStorage _storage;

  @override
  Future<WatchRingPreferences> read() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.isEmpty) {
      return const WatchRingPreferences();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return const WatchRingPreferences();
      }
      final ids = [
        for (final entry in decoded)
          if (entry is String && entry.isNotEmpty) entry,
      ];
      final preferences = watchRingPreferencesFromStoredIds(ids);
      final migrated = preferences.selectedIds;
      // Persist semantic migrations only; capacity correction belongs to the picker.
      if (migrated == null) {
        await _storage.delete(key: _key);
      } else if (!_sameIds(ids, migrated)) {
        await _storage.write(key: _key, value: jsonEncode(migrated));
      }
      return preferences;
    } on FormatException {
      return const WatchRingPreferences();
    }
  }

  @override
  Future<void> write(WatchRingPreferences value) {
    if (value.selectedIds == null) {
      return _storage.delete(key: _key);
    }
    return _storage.write(key: _key, value: jsonEncode(value.migratedIds));
  }
}

bool _sameIds(List<String> a, List<String> b) {
  if (a.length != b.length) {
    return false;
  }
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) {
      return false;
    }
  }
  return true;
}

final class DefaultWatchRingPreferenceStore
    implements WatchRingPreferenceStore {
  const DefaultWatchRingPreferenceStore();

  @override
  Future<WatchRingPreferences> read() async => const WatchRingPreferences();

  @override
  Future<void> write(WatchRingPreferences value) async {}
}
