import 'dart:async';

import 'package:flutter/material.dart';

import '../dashboard/gemini_apps_import.dart';
import '../sync/data_mode.dart';
import '../sync/foreground_activity.dart';
import 'connection_lifecycle.dart';
import 'provider_connection.dart';
import 'provider_connection_row.dart';

final class GeminiAppsPlanRow extends StatefulWidget {
  const GeminiAppsPlanRow({
    super.key,
    required this.connection,
    required this.action,
    required this.buildControls,
    required this.onChanged,
    this.onInitialRead,
  });

  final ProviderConnection connection;
  final GeminiAppsImport action;
  final ConnectionRowControlsBuilder buildControls;
  final Future<void> Function() onChanged;
  final VoidCallback Function()? onInitialRead;

  @override
  State<GeminiAppsPlanRow> createState() => _GeminiAppsPlanRowState();
}

class _GeminiAppsPlanRowState extends State<GeminiAppsPlanRow> {
  late Future<GeminiAppsBinding> _binding;
  VoidCallback? _finishInitialRead;

  @override
  void initState() {
    super.initState();
    widget.action.controlBusy.addListener(_controlChanged);
    _finishInitialRead = widget.onInitialRead?.call();
    _binding = widget.action.readBinding().whenComplete(_completeInitialRead);
  }

  @override
  void didUpdateWidget(GeminiAppsPlanRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (identical(oldWidget.action, widget.action)) return;
    oldWidget.action.controlBusy.removeListener(_controlChanged);
    widget.action.controlBusy.addListener(_controlChanged);
    _binding = widget.action.readBinding();
  }

  void _controlChanged() {
    setState(() {
      if (!widget.action.controlBusy.value) {
        _binding = widget.action.readBinding();
      }
    });
  }

  void _completeInitialRead() {
    _finishInitialRead?.call();
    _finishInitialRead = null;
  }

  Future<void> _run(
    Future<void> Function(ModalRoute<dynamic>, ScaffoldMessengerState) work,
  ) async {
    final route = ModalRoute.of(context);
    if (route == null || !route.isCurrent) return;
    final messenger = ScaffoldMessenger.of(context);
    await widget.action.runControl(() async {
      try {
        await work(route, messenger);
      } catch (error) {
        if (error is ConnectionFetchRetired ||
            error is DataModeRetired ||
            error is ForegroundActivityRetired) {
          return;
        }
        if (route.isCurrent && messenger.mounted) {
          messenger.showSnackBar(
            const SnackBar(content: Text('Could not update Gemini Apps Plan')),
          );
        }
      }
    });
  }

  Future<void> _import(
    Future<GeminiAppsImportAction?> Function() start,
  ) => _run((route, messenger) async {
    final owner = widget.action;
    final onChanged = widget.onChanged;
    final action = await start();
    if (action == null) return;
    try {
      await owner.confirmPresentation(action);
      // Reconciliation can dispose the tapped row while the app route
      // still owns the gesture.
      final navigator = route.navigator;
      final routeContext = route.subtreeContext;
      if (!route.isCurrent ||
          navigator == null ||
          routeContext == null ||
          !routeContext.mounted ||
          !messenger.mounted ||
          (mounted && !identical(widget.action, owner))) {
        return;
      }
      final dialog = DialogRoute<void>(
        context: routeContext,
        themes: InheritedTheme.capture(
          from: routeContext,
          to: navigator.context,
        ),
        traversalEdgeBehavior: TraversalEdgeBehavior.closedLoop,
        builder:
            (context) => _ImportDialog(
              owner: owner,
              action: action,
              messenger: messenger,
              onSelectionChanged: onChanged,
            ),
      );
      // A pop retires the action immediately. Disposal also covers teardown.
      await Future.any<void>([navigator.push(dialog), dialog.completed]);
    } finally {
      await owner.cancel(action);
    }
  });

  Future<void> _start(GeminiAppsImportIntent intent) =>
      _import(() => widget.action.begin(intent));

  Future<void> _retry() =>
      _import(() => widget.action.retry(onSelectionChanged: widget.onChanged));

  Future<void> _disconnect() => _run(
    (_, _) => widget.action.disconnect(onSelectionChanged: widget.onChanged),
  );

  @override
  void dispose() {
    widget.action.controlBusy.removeListener(_controlChanged);
    _completeInitialRead();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<GeminiAppsBinding>(
    future: _binding,
    builder: (context, snapshot) {
      final binding = snapshot.data;
      final loading = snapshot.connectionState != ConnectionState.done;
      final busy = widget.action.controlBusy.value || loading;
      final connected = binding == GeminiAppsBinding.connected;
      final recovery = binding == GeminiAppsBinding.recovery;
      final controls = widget.buildControls(
        status: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (busy)
              const RowProgress()
            else
              Text(switch (binding) {
                GeminiAppsBinding.unbound => 'Not connected',
                GeminiAppsBinding.connected => 'Connected',
                GeminiAppsBinding.recovery => 'Could not save the connection',
                null => 'Connection unavailable',
              }),
            ConnectionActionButtons({
              if (binding == GeminiAppsBinding.unbound)
                'Connect':
                    busy ? null : () => _start(GeminiAppsImportIntent.connect),
              if (connected)
                'Refresh':
                    busy ? null : () => _start(GeminiAppsImportIntent.refresh),
              if (connected)
                'Reconnect':
                    busy
                        ? null
                        : () => _start(GeminiAppsImportIntent.reconnect),
              if (recovery) 'Retry': busy ? null : _retry,
              if (connected || recovery)
                'Disconnect': busy ? null : _disconnect,
              if (binding == null && !loading)
                'Retry check':
                    busy
                        ? null
                        : () => setState(
                          () => _binding = widget.action.readBinding(),
                        ),
            }),
          ],
        ),
      );
      return ProviderConnectionRow(
        icon: Icons.insights_outlined,
        title: widget.connection.listTitle,
        subtitle: widget.connection.listSubtitle,
        status: controls.status,
        actions: controls.actions,
      );
    },
  );
}

class _ImportDialog extends StatefulWidget {
  const _ImportDialog({
    required this.owner,
    required this.action,
    required this.messenger,
    required this.onSelectionChanged,
  });

  final GeminiAppsImport owner;
  final GeminiAppsImportAction action;
  final ScaffoldMessengerState messenger;
  final Future<void> Function() onSelectionChanged;

  @override
  State<_ImportDialog> createState() => _ImportDialogState();
}

class _ImportDialogState extends State<_ImportDialog> {
  bool _opened = false;
  bool _busy = false;
  bool _retired = false;
  GeminiAppsPreview? _preview;
  String? _error;

  @override
  void initState() {
    super.initState();
    unawaited(
      widget.action.retired.then((_) {
        if (mounted) {
          setState(() {
            _retired = true;
            _preview = null;
          });
        }
      }),
    );
  }

  Future<void> _open() async {
    if (_busy || _retired) return;
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.owner.openFirefox(widget.action);
      if (mounted && !_retired) setState(() => _opened = true);
    } catch (_) {
      if (mounted && !_retired)
        setState(() => _error = 'Could not open Firefox');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _paste() async {
    if (_busy || _retired) return;
    setState(() {
      _busy = true;
      _preview = null;
      _error = null;
    });
    try {
      final preview = await widget.owner.paste(widget.action);
      if (mounted && !_retired) setState(() => _preview = preview);
    } catch (_) {
      if (mounted && !_retired) {
        setState(
          () => _error = 'Paste a current reading for this code and account.',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _approve() async {
    if (_busy || _retired) return;
    setState(() => _busy = true);
    final owner = widget.owner;
    final action = widget.action;
    String? feedback;
    try {
      await owner.approve(
        action,
        onSelectionChanged: widget.onSelectionChanged,
      );
      feedback = 'Gemini Apps Plan updated';
    } catch (error) {
      if (error is! ConnectionFetchRetired &&
          error is! DataModeRetired &&
          error is! ForegroundActivityRetired) {
        feedback = 'Could not save Gemini Apps Plan';
      }
    }
    if (feedback != null && !await owner.isApprovalCurrent(action)) {
      feedback = null;
    }
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    final messenger = widget.messenger;
    Navigator.of(context).pop();
    if (feedback != null && messenger.mounted) {
      messenger.showSnackBar(SnackBar(content: Text(feedback)));
    }
  }

  @override
  void dispose() {
    unawaited(widget.owner.cancel(widget.action));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final preview = _preview;
    final localizations = MaterialLocalizations.of(context);
    return AlertDialog(
      title: const Text('Import Gemini Apps Plan'),
      scrollable: true,
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          if (_retired)
            const Text('This import ended. Start a new import.')
          else if (preview == null) ...[
            const Text(
              'In Firefox, sign in and open the extension on Usage Limits. '
              'Enter this code on the extension’s result page, copy the reading, '
              'then return here and tap Paste. The code expires in two minutes.',
            ),
            const SizedBox(height: 12),
            Text(
              widget.action.code,
              key: const ValueKey('gemini-apps-action-code'),
            ),
          ] else ...[
            const Text('Account fingerprint'),
            Text(preview.fingerprint),
            for (final window in preview.windows) ...[
              const SizedBox(height: 12),
              Text(
                '${window.label}: '
                '${window.usedPercent == null ? 'Usage unavailable' : '${window.usedPercentLabel} used'}',
              ),
              if (window.resetsAt case final reset?)
                Text(
                  'Reset ${localizations.formatMediumDate(reset.toLocal())} '
                  '${localizations.formatTimeOfDay(TimeOfDay.fromDateTime(reset.toLocal()))}',
                ),
            ],
          ],
          if (_error case final error?) Text(error),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () {
            unawaited(widget.owner.cancel(widget.action));
            Navigator.of(context).pop();
          },
          child: const Text('Cancel'),
        ),
        if (!_retired && !_opened)
          FilledButton(
            onPressed: _busy ? null : _open,
            child: const Text('Open Firefox'),
          ),
        if (!_retired && _opened)
          TextButton(
            onPressed: _busy ? null : _paste,
            child: const Text('Paste'),
          ),
        if (!_retired && preview != null)
          FilledButton(
            onPressed: _busy ? null : _approve,
            child: const Text('Approve'),
          ),
      ],
    );
  }
}
