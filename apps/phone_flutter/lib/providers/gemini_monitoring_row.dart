import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/material.dart';

import '../dashboard/dashboard_models.dart';

/// One confirmed Providers gesture. Only the row can issue a production receipt.
final class GeminiMonitoringIntent extends Intent {
  GeminiMonitoringIntent._tap([this._accountId, this._projectId])
    : _fromTap = true;

  @visibleForTesting
  GeminiMonitoringIntent.test({String? accountId, String? projectId})
    : _accountId = accountId,
      _projectId = projectId,
      _fromTap = false;

  final String? _accountId;
  final String? _projectId;
  final bool _fromTap;
  bool _used = false;

  ({String? accountId, String? projectId})? consume({
    required bool allowTestReceipt,
  }) {
    if (_used || (!_fromTap && !allowTestReceipt)) return null;
    _used = true;
    return (accountId: _accountId, projectId: _projectId);
  }
}

/// Visible only when the foreground app supplies a staged authorizer.
final class GeminiMonitoringRow extends StatefulWidget {
  const GeminiMonitoringRow({
    super.key,
    required this.onAction,
    required this.onReportChanged,
  });

  final Future<DashboardSnapshot> Function(
    GeminiMonitoringIntent, {
    VoidCallback? onSelectionCommitted,
  })
  onAction;
  final VoidCallback onReportChanged;

  @override
  State<GeminiMonitoringRow> createState() => _GeminiMonitoringRowState();
}

class _GeminiMonitoringRowState extends State<GeminiMonitoringRow> {
  bool _busy = false;

  Future<void> _setup() async {
    var account = '';
    var project = '';
    final intent = await showDialog<GeminiMonitoringIntent>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Set up Gemini API monitoring'),
            content: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  decoration: const InputDecoration(
                    labelText: 'Google account',
                  ),
                  onChanged: (value) => account = value.trim(),
                ),
                TextField(
                  decoration: const InputDecoration(labelText: 'Project ID'),
                  onChanged: (value) => project = value.trim(),
                ),
              ],
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed:
                    () => Navigator.pop(
                      context,
                      GeminiMonitoringIntent._tap(account, project),
                    ),
                child: const Text('Authorize'),
              ),
            ],
          ),
    );
    if (mounted && intent != null) await _run(intent);
  }

  Future<void> _run(GeminiMonitoringIntent intent) async {
    if (_busy) return;
    setState(() => _busy = true);
    final onReportChanged = widget.onReportChanged;
    try {
      final report = await widget.onAction(
        intent,
        onSelectionCommitted: onReportChanged,
      );
      onReportChanged();
      if (!mounted) return;
      if (report.overallStatus != ProviderStatus.stale) return;
    } catch (_) {
      if (!mounted) return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('Gemini API monitoring unavailable')),
    );
  }

  @override
  Widget build(BuildContext context) => Card(
    child: ListTile(
      title: const Text('Gemini API monitoring'),
      subtitle: Wrap(
        children: [
          TextButton(
            onPressed: _busy ? null : _setup,
            child: const Text('Set up'),
          ),
          TextButton(
            onPressed: _busy ? null : () => _run(GeminiMonitoringIntent._tap()),
            child: const Text('Refresh Gemini API'),
          ),
        ],
      ),
    ),
  );
}
