import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../dashboard/dashboard_models.dart';
import '../dashboard/phone_live_bindings.dart';
import '../providers/budget_declarations.dart';
import '../settings/watch_ring_preferences.dart';

/// Prefs / payload cap for the phone home-widget (launcher may show fewer rows).
const phoneWidgetSlotCount = 6;

/// Ordered metric ids for the phone home-screen widget (independent of Watchface).
///
/// `selectedIds == null` means unset → use the default available metrics.
/// An empty list means the user chose zero metrics.
final class PhoneWidgetPreferences {
  const PhoneWidgetPreferences({this.selectedIds});

  final List<String>? selectedIds;

  bool get usesDefaults => selectedIds == null;

  /// Every saved id in order, legacy-normalized and uncapped: reads, saves and
  /// edits keep choices that use no slot, such as an undeclared budget period.
  List<String> get storedIds =>
      _normalizePhoneWidgetIds(selectedIds ?? const <String>[]);

  List<String> get clampedIds =>
      _clampedIds(PhoneLiveBindings.budgetDeclarations);

  /// Clamped selection; Claude windows stay expanded (no Watchface collapse).
  List<String> get migratedIds => slotIds();

  /// Saved ids that use a slot: undeclared budget periods are skipped before
  /// the selection is clamped to [phoneWidgetSlotCount].
  List<String> slotIds({BudgetDeclarations? budgetDeclarations}) {
    final declarations =
        budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
    return migratePhoneWidgetSelectedIds(_clampedIds(declarations));
  }

  List<String> _clampedIds(BudgetDeclarations declarations) {
    final slotted = [
      for (final id in selectedIds ?? const <String>[])
        if (!isUndeclaredBudgetRing(id, budgetDeclarations: declarations)) id,
    ];
    return slotted.take(phoneWidgetSlotCount).toList(growable: false);
  }
}

/// Storage → prefs, reading an all-retired selection as unset.
///
/// Mirrors [watchRingPreferencesFromStoredIds]: an empty stored list is the
/// user's "no metrics", while an emptied one only means the ids are gone.
PhoneWidgetPreferences phoneWidgetPreferencesFromStoredIds(List<String> ids) {
  final migrated = _normalizePhoneWidgetIds(ids);
  if (ids.isNotEmpty && migrated.isEmpty) {
    return const PhoneWidgetPreferences();
  }
  return PhoneWidgetPreferences(selectedIds: migrated);
}

/// Phone-widget prefs migration: keep Claude windows and purchased meters.
///
/// Rewrites the retired Watchface-only [claudePlanRingId] into expanded window
/// ids so an older Claude selection is not dropped on upgrade, and drops the
/// [retiredBudgetRingIds] the summed budgets used to occupy.
List<String> migratePhoneWidgetSelectedIds(List<String> ids) {
  final normalized = _normalizePhoneWidgetIds(ids);
  return normalized.take(phoneWidgetSlotCount).toList(growable: false);
}

List<String> _normalizePhoneWidgetIds(List<String> ids) {
  final out = <String>[];
  for (final id in ids) {
    if (retiredBudgetRingIds.contains(id)) {
      continue;
    }
    if (id == claudePlanRingId) {
      for (final windowId in claudePlanWindowRingIds) {
        if (!out.contains(windowId)) {
          out.add(windowId);
        }
      }
      continue;
    }
    if (!out.contains(id)) {
      out.add(id);
    }
  }
  return out.toList(growable: false);
}

/// Phone home-widget catalog: budgets, every Claude plan window, purchased meters.
List<WatchRingMetric> phoneWidgetCatalog(
  DashboardSnapshot? snapshot, {
  Iterable<ConnectionReportingOutcome> reportingOutcomes = const [],
  bool localCapsAvailable = true,
  BudgetDeclarations? budgetDeclarations,
}) {
  return watchRingCatalog(
    snapshot,
    reportingOutcomes: reportingOutcomes,
    includePurchased: true,
    collapseClaudePlan: false,
    collapseCodexPlan: false,
    localCapsAvailable: localCapsAvailable,
    budgetDeclarations: budgetDeclarations,
    // The widget has rows, not bands: nothing to split, so both Cursor pools
    // stay selectable on their own.
  );
}

/// Widget eligibility is local: a known expense needs no local cap.
bool phoneWidgetMetricIsAvailable(WatchRingMetric metric) =>
    connectionFromBudgetRingId(metric.id) != null
        ? metric.spent != null
        : metric.isAvailable;

/// A saved budget its source declares stays a row while its spend is unknown.
bool _savedUnknownBudget(
  WatchRingMetric metric,
  BudgetDeclarations declarations,
) =>
    metric.spent == null &&
    connectionFromBudgetRingId(metric.id) != null &&
    !isUndeclaredBudgetRing(metric.id, budgetDeclarations: declarations);

/// A percentage requires both a usable cap and the reported percentage.
int? phoneWidgetRemainingPercent(WatchRingMetric metric) {
  if (connectionFromBudgetRingId(metric.id) != null) {
    final spent = metric.spent;
    final cap = metric.limit;
    if (spent == null ||
        cap == null ||
        cap.minorUnits <= 0 ||
        cap.currency != spent.currency)
      return null;
  }
  final used = metric.usedPercent;
  return used == null || !used.isFinite || used < 0
      ? null
      : (100 - used).clamp(0, 100).round();
}

String phoneWidgetMetricValue(WatchRingMetric metric) {
  if (connectionFromBudgetRingId(metric.id) == null) {
    final percent = phoneWidgetRemainingPercent(metric);
    return percent == null ? 'Unavailable' : '$percent% left';
  }
  final spent = metric.spent;
  if (spent == null) return 'Unavailable';
  final cap = metric.limit;
  if (cap == null) return '${phoneWidgetMoneyText(spent)} spent · No cap';
  if (cap.minorUnits <= 0 || cap.currency != spent.currency) {
    return '${phoneWidgetMoneyText(spent)} spent · Cap unavailable';
  }
  final percent = phoneWidgetRemainingPercent(metric);
  return '${phoneWidgetMoneyText(spent)} spent / ${phoneWidgetMoneyText(cap)} cap · '
      '${percent == null ? 'Percentage unavailable' : '$percent% left'}';
}

/// Avoid abs overflow for the minimum signed minor-unit value.
String phoneWidgetMoneyText(Money money) {
  final amount = BigInt.parse(money.minorUnits.toString());
  final absolute = amount.abs();
  final hundred = BigInt.from(100);
  return '${amount.isNegative ? '-' : ''}${money.currency} '
      '${absolute ~/ hundred}.${(absolute % hundred).toString().padLeft(2, '0')}';
}

String phoneWidgetMetricSubtitle(
  WatchRingMetric metric, {
  bool localCapsAvailable = true,
}) {
  if (connectionFromBudgetRingId(metric.id) != null) {
    if (!localCapsAvailable) {
      final spent = metric.spent;
      final subtitle =
          spent == null
              ? 'Spend and local cap unavailable'
              : '${phoneWidgetMoneyText(spent)} spent · Cap unavailable';
      return metric.withCoverage(subtitle);
    }
    return metric.withCoverage(
      '${phoneWidgetMetricValue(metric)} · ${metric.status.label}',
    );
  }
  return phoneWidgetMetricIsAvailable(metric)
      ? metric.catalogSubtitle
      : metric.unavailableReason ?? 'Unavailable · ${metric.status.label}';
}

/// Resolves widget metrics in prefs order, retaining declared saved unknown budgets.
///
/// Exhausted meters (`usedPercent >= 100`) stay selectable / visible as 0% left
/// so sibling pools (e.g. Cursor Models + Other Models) remain together.
List<WatchRingMetric> resolvePhoneWidgetMetrics(
  DashboardSnapshot snapshot,
  PhoneWidgetPreferences preferences, {
  BudgetDeclarations? budgetDeclarations,
}) {
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  if (preferences.usesDefaults) {
    return _defaultPhoneWidgetMetrics(snapshot, declarations);
  }

  final catalog = {
    for (final metric in phoneWidgetCatalog(
      snapshot,
      budgetDeclarations: declarations,
    ))
      metric.id: metric,
  };
  return [
    for (final id in preferences.slotIds(budgetDeclarations: declarations))
      if (catalog[id] case final metric?
          when phoneWidgetMetricIsAvailable(metric) ||
              _savedUnknownBudget(metric, declarations))
        metric,
  ];
}

/// Defaults: plan windows first, then purchased, then budgets.
List<WatchRingMetric> _defaultPhoneWidgetMetrics(
  DashboardSnapshot snapshot,
  BudgetDeclarations declarations,
) {
  final purchasedIds = _purchasedAllowanceRingIds(snapshot);
  final plans = <WatchRingMetric>[];
  final purchased = <WatchRingMetric>[];
  final budgets = <WatchRingMetric>[];
  final rows = phoneWidgetCatalog(snapshot, budgetDeclarations: declarations);
  for (final metric in rows) {
    if (!phoneWidgetMetricIsAvailable(metric)) {
      continue;
    }
    if (metric.id.startsWith('budget.')) {
      budgets.add(metric);
    } else if (purchasedIds.contains(metric.id)) {
      purchased.add(metric);
    } else {
      plans.add(metric);
    }
  }
  return [
    ...plans,
    ...purchased,
    ...budgets,
  ].take(phoneWidgetSlotCount).toList(growable: false);
}

Set<String> _purchasedAllowanceRingIds(DashboardSnapshot snapshot) {
  return {
    for (final account in snapshot.accounts)
      for (final allowance in account.allowances)
        if (allowance.source == AllowanceSource.purchased)
          'allowance.${account.provider}.${allowance.id}',
  };
}

/// Display order for the launcher: tightest remaining first; keep 0% left rows.
List<WatchRingMetric> orderPhoneWidgetMetrics(
  List<WatchRingMetric> metrics, {
  int maxSlots = phoneWidgetSlotCount,
}) {
  final rows = [...metrics];
  rows.sort((a, b) {
    final usedCmp = (b.usedPercent ?? 0).compareTo(a.usedPercent ?? 0);
    if (usedCmp != 0) {
      return usedCmp;
    }
    return a.id.compareTo(b.id);
  });
  return rows.take(maxSlots).toList(growable: false);
}

/// Short subtitle for Widget tab preview.
String phoneWidgetPayloadSubtitle(
  DashboardSnapshot snapshot,
  PhoneWidgetPreferences preferences, {
  BudgetDeclarations? budgetDeclarations,
}) {
  final declarations =
      budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
  final metrics = orderPhoneWidgetMetrics(
    resolvePhoneWidgetMetrics(
      snapshot,
      preferences,
      budgetDeclarations: declarations,
    ),
  );
  final slotIds = preferences.slotIds(budgetDeclarations: declarations);
  if (metrics.isEmpty) {
    if (preferences.usesDefaults) return 'No default metrics available';
    return slotIds.isEmpty
        ? 'No metrics selected'
        : '${slotIds.length} selected · No current metrics available';
  }
  final configured = preferences.usesDefaults ? metrics.length : slotIds.length;
  if (metrics.length == 1 && configured == 1) {
    final metric = metrics.single;
    return '${metric.catalogTitle} · ${phoneWidgetMetricValue(metric)}';
  }
  final unavailable =
      configured - metrics.where(phoneWidgetMetricIsAvailable).length;
  return '$configured selected · ${metrics.length} current metrics · '
      '${metrics.map((m) => m.catalogTitle).join(', ')}'
      '${unavailable > 0 ? ' · $unavailable unavailable' : ''}';
}

abstract interface class PhoneWidgetPreferenceStore {
  Future<PhoneWidgetPreferences> read();

  Future<void> write(PhoneWidgetPreferences value);
}

final class SecurePhoneWidgetPreferenceStore
    implements PhoneWidgetPreferenceStore {
  SecurePhoneWidgetPreferenceStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  static const _key = 'wardpulse.widget.selectedIds';

  final FlutterSecureStorage _storage;

  @override
  Future<PhoneWidgetPreferences> read() async {
    final raw = await _storage.read(key: _key);
    if (raw == null || raw.trim().isEmpty) {
      return const PhoneWidgetPreferences();
    }
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        return const PhoneWidgetPreferences();
      }
      final ids = [
        for (final entry in decoded)
          if (entry is String) entry,
      ];
      // Side-effect-free: a headless read must not overwrite a newer save.
      // Migration is deterministic; the next save stores the migrated form.
      return phoneWidgetPreferencesFromStoredIds(ids);
    } on FormatException {
      return const PhoneWidgetPreferences();
    }
  }

  @override
  Future<void> write(PhoneWidgetPreferences value) {
    if (value.selectedIds == null) {
      return _storage.delete(key: _key);
    }
    return _storage.write(key: _key, value: jsonEncode(value.storedIds));
  }
}

final class DefaultPhoneWidgetPreferenceStore
    implements PhoneWidgetPreferenceStore {
  const DefaultPhoneWidgetPreferenceStore();

  @override
  Future<PhoneWidgetPreferences> read() async => const PhoneWidgetPreferences();

  @override
  Future<void> write(PhoneWidgetPreferences value) async {}
}
