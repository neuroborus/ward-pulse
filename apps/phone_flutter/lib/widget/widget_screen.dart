import 'package:flutter/material.dart';

import '../app/catalog_outline.dart';
import '../app/pull_to_refresh_list.dart';
import '../dashboard/dashboard_models.dart';
import '../dashboard/phone_live_bindings.dart';
import '../providers/budget_declarations.dart';
import '../settings/watch_ring_preferences.dart';
import 'phone_widget_preferences.dart';

/// Phone home-widget metric slots and a compact preview of the next widget payload.
class WidgetScreen extends StatefulWidget {
  const WidgetScreen({
    super.key,
    required this.snapshot,
    required this.preferences,
    required this.onPreferencesChanged,
    required this.onRefresh,
    this.reportingOutcomes = const [],
    this.saving = false,
    this.localCapsAvailable = true,
    this.budgetDeclarations,
  });

  final DashboardSnapshot? snapshot;
  final Iterable<ConnectionReportingOutcome> reportingOutcomes;
  final PhoneWidgetPreferences? preferences;
  final bool saving;
  final bool localCapsAvailable;

  /// Budget periods each source declares; defaults to
  /// [PhoneLiveBindings.budgetDeclarations].
  final BudgetDeclarations? budgetDeclarations;
  final Future<void> Function(
    PhoneWidgetPreferences Function(PhoneWidgetPreferences current) update,
  )
  onPreferencesChanged;

  /// Pull-to-refresh reload, shared with the app-bar action.
  final Future<void> Function() onRefresh;

  @override
  State<WidgetScreen> createState() => _WidgetScreenState();
}

class _WidgetScreenState extends State<WidgetScreen> {
  /// The selection the picker offers: saved ids that use a slot, or defaults.
  List<String> _selectionIds(
    DashboardSnapshot? snapshot,
    PhoneWidgetPreferences preferences,
    BudgetDeclarations declarations,
  ) {
    if (!preferences.usesDefaults || snapshot == null) {
      return preferences.slotIds(
        snapshot: snapshot,
        budgetDeclarations: declarations,
      );
    }
    return [
      for (final metric in resolvePhoneWidgetMetrics(
        snapshot,
        preferences,
        budgetDeclarations: declarations,
      ))
        metric.id,
    ];
  }

  Future<void> _toggleMetric(
    WidgetScreen picker,
    String id, {
    required bool selected,
    bool available = false,
  }) async {
    final messenger = ScaffoldMessenger.of(context);
    final declarations =
        picker.budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
    try {
      await picker.onPreferencesChanged((current) {
        final offered = _selectionIds(picker.snapshot, current, declarations);
        // An edit keeps every saved id, including those that use no slot.
        final ids =
            current.usesDefaults ? [...offered] : [...current.storedIds];
        if (selected) {
          if (!available ||
              offered.contains(id) ||
              offered.length >= phoneWidgetSlotCount) {
            return current;
          }
          ids.add(id);
        } else if (!ids.remove(id)) {
          return current;
        }
        return PhoneWidgetPreferences(selectedIds: ids);
      });
    } catch (_) {
      if (messenger.mounted) {
        messenger.showSnackBar(
          const SnackBar(content: Text('Could not update widget metrics')),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final picker = widget;
    final snapshot = picker.snapshot;
    final preferences = picker.preferences;
    final declarations =
        picker.budgetDeclarations ?? PhoneLiveBindings.budgetDeclarations;
    final selectedIds =
        preferences == null
            ? const <String>[]
            : _selectionIds(snapshot, preferences, declarations);
    final reported = phoneWidgetCatalog(
      snapshot,
      reportingOutcomes: picker.reportingOutcomes,
      localCapsAvailable: picker.localCapsAvailable,
      budgetDeclarations: declarations,
    );
    final reportedIds = reported.map((metric) => metric.id).toSet();
    final inactiveIds = [
      for (final id in preferences?.storedIds ?? const <String>[])
        if (!selectedIds.contains(id)) id,
    ];
    final catalog = [
      ...reported,
      for (final id in selectedIds)
        if (!reportedIds.contains(id))
          WatchRingMetric(
            id: id,
            label: 'Saved metric: $id',
            usedPercent: null,
            status: ProviderStatus.unknown,
            unavailableReason:
                'This saved metric is not currently reported. Deselect it to remove the choice.',
          ),
    ];
    final usedSlots = selectedIds.length;

    return PullToRefreshList(
      onRefresh: widget.onRefresh,
      children: [
        const _SectionHeader(title: 'Widget metrics'),
        Card(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ListTile(
                leading: const Icon(Icons.widgets_outlined),
                title: const Text('Home screen widget'),
                trailing: widget.saving ? const Text('Saving…') : null,
                subtitle: Text(
                  // Same reason as Watchface: the count explains a greyed row
                  // that the cap alone leaves looking broken.
                  preferences == null
                      ? 'Widget preferences unavailable'
                      : '$usedSlots of $phoneWidgetSlotCount slots used · '
                          'independent of Watchface · Claude windows stay separate · '
                          'reported expenses and allowance details · exhausted pools show as 0% left',
                ),
              ),
              if (preferences != null && catalog.isEmpty) ...[
                const Divider(height: 1),
                const ListTile(
                  title: Text('No metrics yet'),
                  subtitle: Text(
                    'Connect a provider under Providers · plan windows and '
                    'reported expenses fill these slots.',
                  ),
                ),
              ],
              if (preferences != null)
                CatalogOutline(
                  catalog: catalog,
                  rowBuilder:
                      (metric, title) => _MetricTile(
                        metric: metric,
                        title: title,
                        selected: selectedIds.contains(metric.id),
                        atCapacity: selectedIds.length >= phoneWidgetSlotCount,
                        localCapsAvailable: picker.localCapsAvailable,
                        onChanged:
                            (value) => _toggleMetric(
                              picker,
                              metric.id,
                              selected: value,
                              available: phoneWidgetMetricIsAvailable(metric),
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
                      onPressed:
                          () => _toggleMetric(picker, id, selected: false),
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
              title: const Text('Next widget payload'),
              subtitle: Text(
                preferences == null || !picker.localCapsAvailable
                    ? 'Unavailable'
                    : phoneWidgetPayloadSubtitle(
                      snapshot,
                      preferences,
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

class _MetricTile extends StatelessWidget {
  const _MetricTile({
    required this.metric,
    required this.title,
    required this.selected,
    required this.atCapacity,
    required this.localCapsAvailable,
    required this.onChanged,
  });

  final WatchRingMetric metric;
  final String title;
  final bool selected;
  final bool atCapacity;
  final bool localCapsAvailable;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final available = phoneWidgetMetricIsAvailable(metric);
    final canToggle = selected || (available && !atCapacity);
    final reason = available ? null : metric.unavailableReason;
    return CheckboxListTile(
      secondary:
          reason == null
              ? const Icon(Icons.data_usage_outlined)
              : Tooltip(message: reason, child: const Icon(Icons.help_outline)),
      title: Text(title),
      subtitle: Text(
        phoneWidgetMetricSubtitle(
          metric,
          localCapsAvailable: localCapsAvailable,
        ),
      ),
      value: selected,
      onChanged: canToggle ? (value) => onChanged(value ?? false) : null,
    );
  }
}
