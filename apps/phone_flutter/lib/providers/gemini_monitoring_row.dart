import 'package:flutter/material.dart';

import '../dashboard/dashboard_models.dart';
import 'provider_connection.dart';
import 'provider_connection_row.dart';

typedef GeminiMonitoringTap =
    ({
      String? projectId,
      Future<bool> Function(String account, String project) confirmAccount,
      String? testAccountId,
    });

final _geminiProjectPattern = RegExp(r'^[a-z][a-z0-9-]{4,28}[a-z0-9]$');

bool isGeminiProjectId(String value) =>
    _geminiProjectPattern.matchAsPrefix(value)?.end == value.length;

typedef GeminiReportFeedback =
    void Function(DashboardSnapshot report, {required bool updated});

enum GeminiMonitoringBinding { unbound, saved, verified }

final class GeminiMonitoringCancelled implements Exception {
  const GeminiMonitoringCancelled();
}

final class GeminiMonitoringUnavailable implements Exception {
  const GeminiMonitoringUnavailable([this.message = defaultMessage]);

  static const defaultMessage = 'Gemini API monitoring unavailable';
  final String message;
  @override
  String toString() => message;
}

/// A one-use Providers gesture. Only the row can issue a production receipt.
final class GeminiMonitoringIntent extends Intent {
  GeminiMonitoringIntent._tap({
    String? projectId,
    required _ConfirmAccount confirm,
  }) : _tapData = (
         projectId: projectId,
         confirmAccount: confirm,
         testAccountId: null,
       ),
       _fromTap = true;

  @visibleForTesting
  GeminiMonitoringIntent.test({String? accountId, String? projectId})
    : _tapData = (
        projectId: projectId,
        confirmAccount: _confirmTestAccount,
        testAccountId: accountId,
      ),
      _fromTap = false;

  static final _consumed = Expando<bool>();
  static Future<bool> _confirmTestAccount(
    String account,
    String project,
  ) async => true;

  final GeminiMonitoringTap _tapData;
  final bool _fromTap;

  GeminiMonitoringTap? consume({required bool allowTestReceipt}) {
    if (_consumed[this] == true || (!_fromTap && !allowTestReceipt))
      return null;
    _consumed[this] = true;
    return _tapData;
  }
}

typedef _ConfirmAccount = Future<bool> Function(String account, String project);

final class GeminiMonitoringRow extends StatefulWidget {
  const GeminiMonitoringRow({
    super.key,
    required this.connection,
    required this.readBinding,
    required this.bindingChanges,
    required this.onAction,
    required this.onDisconnect,
    required this.onReportChanged,
    this.onInitialRead,
  });

  final ProviderConnection connection;
  final Future<GeminiMonitoringBinding> Function() readBinding;
  final Listenable bindingChanges;
  final Future<DashboardSnapshot> Function(
    GeminiMonitoringIntent, {
    VoidCallback? onSelectionCommitted,
    GeminiReportFeedback? onReport,
    ValueChanged<GeminiMonitoringUnavailable>? onFailure,
  })
  onAction;
  final Future<void> Function(VoidCallback) onDisconnect;
  final VoidCallback onReportChanged;
  final VoidCallback Function()? onInitialRead;

  @override
  State<GeminiMonitoringRow> createState() => _GeminiMonitoringRowState();
}

class _GeminiMonitoringRowState extends State<GeminiMonitoringRow> {
  late Future<GeminiMonitoringBinding> _binding;
  VoidCallback? _finishInitialRead;
  var _operation = 0;
  var _busy = false;
  var _disconnecting = false;

  @override
  void initState() {
    super.initState();
    widget.bindingChanges.addListener(_reloadBinding);
    _finishInitialRead = widget.onInitialRead?.call();
    _binding = widget.readBinding().whenComplete(_endInitialRead);
  }

  @override
  void didUpdateWidget(GeminiMonitoringRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.bindingChanges == widget.bindingChanges) return;
    oldWidget.bindingChanges.removeListener(_reloadBinding);
    widget.bindingChanges.addListener(_reloadBinding);
    _binding = widget.readBinding();
  }

  void _reloadBinding() {
    setState(() {
      _binding = widget.readBinding();
    });
  }

  void _endInitialRead() {
    _finishInitialRead?.call();
    _finishInitialRead = null;
  }

  @override
  void dispose() {
    widget.bindingChanges.removeListener(_reloadBinding);
    _endInitialRead();
    super.dispose();
  }

  Future<void> _setup() async {
    final form = GlobalKey<FormState>();
    var project = '';
    final chosen = await showDialog<String>(
      context: context,
      builder:
          (context) => AlertDialog(
            title: const Text('Set up Gemini API monitoring'),
            content: Form(
              key: form,
              child: TextFormField(
                decoration: const InputDecoration(labelText: 'Project ID'),
                autocorrect: false,
                onChanged: (value) => project = value,
                validator:
                    (value) =>
                        isGeminiProjectId(value ?? '')
                            ? null
                            : 'Enter a valid Google Cloud project ID.',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: () {
                  if (form.currentState!.validate())
                    Navigator.pop(context, project);
                },
                child: const Text('Choose Google account'),
              ),
            ],
          ),
    );
    if (!mounted || chosen == null) return;
    await _run(project: chosen);
  }

  Future<bool> _confirmAccount(
    String account,
    String project,
    int operation,
  ) async {
    if (!mounted || operation != _operation) return false;
    return await showDialog<bool>(
          context: context,
          builder:
              (context) => AlertDialog(
                title: const Text('Confirm Gemini API connection'),
                scrollable: true,
                content: Text('Google account: $account\nProject ID: $project'),
                actions: [
                  TextButton(
                    onPressed: () => Navigator.pop(context, false),
                    child: const Text('Cancel'),
                  ),
                  FilledButton(
                    onPressed: () => Navigator.pop(context, true),
                    child: const Text('Confirm'),
                  ),
                ],
              ),
        ) ==
        true;
  }

  void _message(String text) =>
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));

  Future<void> _run({String? project}) async {
    if (_busy || _disconnecting) return;
    final operation = ++_operation;
    setState(() => _busy = true);
    final onReportChanged = widget.onReportChanged;
    final messenger = ScaffoldMessenger.of(context);
    var feedbackShown = false;
    void showFeedback(String message) {
      if (messenger.mounted) {
        messenger.showSnackBar(SnackBar(content: Text(message)));
        feedbackShown = true;
      }
    }

    try {
      await widget.onAction(
        GeminiMonitoringIntent._tap(
          projectId: project,
          confirm:
              (account, project) =>
                  _confirmAccount(account, project, operation),
        ),
        onSelectionCommitted: onReportChanged,
        onReport: (report, {required updated}) {
          onReportChanged();
          if (report.overallStatus != ProviderStatus.ok ||
              report.accounts.isEmpty) {
            showFeedback(GeminiMonitoringUnavailable.defaultMessage);
          } else if (updated) {
            showFeedback('Gemini API report updated');
          }
        },
        onFailure: (error) => showFeedback(error.message),
      );
    } on GeminiMonitoringUnavailable catch (error) {
      // Admission can fail before the action publishes feedback.
      if (!feedbackShown &&
          mounted &&
          operation == _operation &&
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        showFeedback(error.message);
      }
    } catch (_) {
      // The action reports current outcomes and silently retires stale attempts.
    } finally {
      if (mounted && operation == _operation) {
        setState(() => _busy = false);
      }
    }
  }

  Future<void> _disconnect() async {
    ++_operation;
    setState(() => _disconnecting = true);
    try {
      await widget.onDisconnect(widget.onReportChanged);
    } on GeminiMonitoringCancelled {
      // A mode change retired the operation.
    } catch (_) {
      if (mounted) _message('Could not finish Gemini API disconnect');
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _disconnecting = false;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<GeminiMonitoringBinding>(
    future: _binding,
    builder: (context, snapshot) {
      final loading = snapshot.connectionState != ConnectionState.done;
      final binding = loading ? null : snapshot.data;
      final saved =
          binding != null && binding != GeminiMonitoringBinding.unbound;
      final busy = _busy || _disconnecting;
      final setup = busy || binding == null ? null : _setup;
      return ProviderConnectionRow(
        icon: Icons.insights_outlined,
        title: widget.connection.listTitle,
        subtitle: widget.connection.listSubtitle,
        onTap: setup,
        status: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (busy || loading)
              const RowProgress()
            else
              Text(switch (binding) {
                GeminiMonitoringBinding.unbound => 'Not connected',
                GeminiMonitoringBinding.saved =>
                  'Account verification required',
                GeminiMonitoringBinding.verified => 'Google account verified',
                null => 'Connection unavailable',
              }),
            Wrap(
              children: [
                if (binding != null)
                  TextButton(
                    onPressed: setup,
                    child: Text(saved ? 'Reconnect' : 'Connect'),
                  ),
                if (binding == GeminiMonitoringBinding.verified)
                  TextButton(
                    onPressed: busy ? null : _run,
                    child: const Text('Refresh'),
                  ),
                if (saved)
                  TextButton(
                    onPressed: _disconnecting ? null : _disconnect,
                    child: const Text('Disconnect'),
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
}
