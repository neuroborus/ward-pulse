import 'package:flutter/material.dart';

import '../app/catalog_outline.dart';
import '../app/pull_to_refresh_list.dart';
import '../dashboard/dashboard_models.dart';
import '../dashboard/phone_live_bindings.dart';
import '../providers/budget_declarations.dart';
import '../providers/claude_plan_pause.dart';
import '../settings/watch_ring_preferences.dart';

/// Wear / WFF ring slots and a compact preview of the next watch payload.
class WatchfaceScreen extends StatefulWidget {
  const WatchfaceScreen({
    super.key,
    required this.snapshot,
    required this.ringPreferences,
    required this.onRingPreferencesChanged,
    required this.onRefresh,
    this.reportingOutcomes = const [],
    this.saving = false,
    this.localCapsAvailable = true,
    this.claudePlanPaused = claudePlanPausedInBuild,
    this.budgetDeclarations,
  });

  final DashboardSnapshot? snapshot;
  final Iterable<ConnectionReportingOutcome> reportingOutcomes;
  final WatchRingPreferences? ringPreferences;
  final bool saving;
  final bool localCapsAvailable;

  /// The capability policy of the shown data; paused Claude plan choices stay
  /// saved but use no slots.
  final bool claudePlanPaused;

  /// Budget periods each source declares; defaults to
  /// [PhoneLiveBindings.budgetDeclarations].
  final BudgetDeclarations? budgetDeclarations;
  final Future<void> Function(
    WatchRingPreferences Function(WatchRingPreferences current) update, {
    required String ringId,
    required bool selected,
  })
  onRingPreferencesChanged;

  /// Pull-to-refresh reload, shared with the app-bar action.
  final Future<void> Function() onRefresh;

  @override
  State<WatchfaceScreen> createState() => _WatchfaceScreenState();
}

class _WatchfaceScreenState extends State<WatchfaceScreen> {
  Future<void> _toggleRing(
    WatchfaceScreen picker,
    String id, {
    required bool selected,
    bool available = false,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final declarations =
        picker.budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
    try {
      await picker.onRingPreferencesChanged(
        (current) {
          final paused = picker.claudePlanPaused;
          final ids = [
            if (current.usesDefaults)
              ...watchRingSelectionIds(
                picker.snapshot,
                current,
                claudePlanPaused: paused,
                budgetDeclarations: declarations,
              )
            else
              ...current.migratedIds,
          ];
          if (selected) {
            if (!available || ids.contains(id)) return current;
            ids.add(id);
            final reason = watchRingCapacityReason(
              ids,
              claudePlanPaused: paused,
              budgetDeclarations: declarations,
              snapshot: picker.snapshot,
            );
            if (reason != null) return current;
          } else if (!ids.remove(id)) {
            return current;
          }
          return WatchRingPreferences(selectedIds: ids);
        },
        ringId: id,
        selected: selected,
      );
    } catch (_) {
      if (messenger.mounted) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Could not update ring slots')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final picker = widget;
    final snapshot = picker.snapshot;
    final preferences = picker.ringPreferences;
    final declarations =
        picker.budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
    final defaultsUnavailable =
        preferences?.usesDefaults == true &&
        snapshot != null &&
        !picker.localCapsAvailable;
    final selectedIds =
        preferences == null || defaultsUnavailable
            ? const <String>[]
            : watchRingSelectionIds(
              snapshot,
              preferences,
              claudePlanPaused: picker.claudePlanPaused,
              budgetDeclarations: declarations,
            );
    final inactiveIds = [
      for (final id in preferences?.migratedIds ?? const <String>[])
        if (!selectedIds.contains(id) ||
            isUndeclaredBudgetRing(id, budgetDeclarations: declarations))
          id,
    ];
    final reported = watchRingCatalog(
      snapshot,
      reportingOutcomes: picker.reportingOutcomes,
      localCapsAvailable: picker.localCapsAvailable,
      claudePlanPaused: picker.claudePlanPaused,
      budgetDeclarations: declarations,
    );
    final reportedIds = reported.map((metric) => metric.id).toSet();
    final catalog = [
      ...reported,
      // Undeclared budgets are removable outside the active slots.
      for (final id in selectedIds)
        if (!reportedIds.contains(id) &&
            !isUndeclaredBudgetRing(id, budgetDeclarations: declarations))
          WatchRingMetric(
            id: id,
            label: 'Saved metric: $id',
            usedPercent: null,
            status: ProviderStatus.unknown,
            unavailableReason:
                'This saved metric is not currently reported. Deselect it to remove the choice.',
          ),
    ];
    final capacityReason = watchRingCapacityReason(
      selectedIds,
      claudePlanPaused: picker.claudePlanPaused,
      budgetDeclarations: declarations,
      snapshot: snapshot,
    );
    final usedSlots = watchRingSlotCost(
      selectedIds,
      claudePlanPaused: picker.claudePlanPaused,
      budgetDeclarations: declarations,
      snapshot: snapshot,
    );

    return PullToRefreshList(
      onRefresh: widget.onRefresh,
      children: [
        const _SectionHeader(title: 'Ring slots'),
        Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                leading: const Icon(Icons.watch_outlined),
                title: const Text('Wear & watch face'),
                trailing: widget.saving ? const Text('Saving…') : null,
                subtitle: Text(
                  // The count, not the cap: a full stack greys every unpicked
                  // row, and without it that reads as a fault rather than a
                  // slot to free.
                  preferences == null
                      ? 'Ring preferences unavailable'
                      : defaultsUnavailable
                      ? 'Default ring choices unavailable'
                      : '$usedSlots of $watchRingSlotCount slots used · '
                          'unavailable ones stay off the watch',
                ),
              ),
              if (capacityReason != null) ...[
                const Divider(height: 1),
                ListTile(
                  leading: const Icon(Icons.tune),
                  title: const Text('Correct ring choices'),
                  subtitle: Text(
                    '$capacityReason\nWatch updates are paused until your choices fit. '
                    'The last watch summary is kept; phone and widget updates continue.',
                  ),
                ),
              ],
              if (preferences != null && reported.isEmpty) ...[
                const Divider(height: 1),
                const ListTile(
                  title: Text('No metrics yet'),
                  subtitle: Text(
                    'Connect a provider under Providers · plan windows and '
                    'budget limits fill these slots.',
                  ),
                ),
              ],
              if (preferences != null)
                CatalogOutline(
                  catalog: catalog,
                  rowBuilder:
                      (metric, title) => _WatchRingTile(
                        metric: metric,
                        title: title,
                        selected: selectedIds.contains(metric.id),
                        capacityReason: watchRingCapacityReason(
                          [...selectedIds, metric.id],
                          claudePlanPaused: picker.claudePlanPaused,
                          budgetDeclarations: declarations,
                          snapshot: snapshot,
                        ),
                        onChanged:
                            (value) => _toggleRing(
                              picker,
                              metric.id,
                              selected: value,
                              available: metric.isAvailable,
                            ),
                      ),
                ),
            ],
          ),
        ),
        if (inactiveIds.isNotEmpty) ...[
          const SizedBox(height: 16),
          const _SectionHeader(title: 'Saved choices outside slots'),
          Card(
            child: Column(
              children: [
                for (final id in inactiveIds)
                  ListTile(
                    title: Text('Saved metric: $id'),
                    trailing: TextButton(
                      onPressed: () => _toggleRing(picker, id, selected: false),
                      child: const Text('Remove'),
                    ),
                  ),
              ],
            ),
          ),
        ],
        if (snapshot != null) ...[
          const SizedBox(height: 16),
          const _SectionHeader(title: 'Preview'),
          Card(
            child: ListTile(
              leading: const Icon(Icons.preview_outlined),
              title: const Text('Next watch payload'),
              subtitle: Text(
                preferences == null || !picker.localCapsAvailable
                    ? 'Unavailable'
                    : watchRingPayloadSubtitle(
                      snapshot,
                      preferences,
                      claudePlanPaused: picker.claudePlanPaused,
                      budgetDeclarations: declarations,
                    ),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    );
  }
}

class _WatchRingTile extends StatelessWidget {
  const _WatchRingTile({
    required this.metric,
    required this.title,
    required this.selected,
    required this.capacityReason,
    required this.onChanged,
  });

  final WatchRingMetric metric;
  final String title;
  final bool selected;
  final String? capacityReason;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final canToggle =
        selected || (metric.isAvailable && capacityReason == null);
    final reason =
        metric.unavailableReason ?? (selected ? null : capacityReason);
    return CheckboxListTile(
      secondary:
          reason == null
              ? const Icon(Icons.data_usage_outlined)
              : Tooltip(message: reason, child: const Icon(Icons.help_outline)),
      title: Text(title),
      subtitle: Text(
        metric.isAvailable && !selected && capacityReason != null
            ? '${metric.catalogSubtitle}\n$capacityReason'
            : metric.catalogSubtitle,
      ),
      value: selected,
      onChanged: canToggle ? (value) => onChanged(value ?? false) : null,
    );
  }
}
