import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../app/pull_to_refresh_list.dart';
import '../app/surface_order.dart';
import '../dashboard/dashboard_models.dart';
import '../dashboard/gemini_apps_import.dart';
import '../dashboard/gemini_monitoring_connection.dart';
import '../dashboard/phone_live_bindings.dart';
import '../settings/alert_threshold_preferences.dart';
import 'alert_threshold_dialogs.dart';
import 'claude_account_row.dart';
import 'claude_account_service.dart';
import 'claude_plan_pause.dart';
import 'codex_account_row.dart';
import 'codex_account_service.dart';
import 'credential_dialog.dart';
import 'cursor_plan_row.dart';
import 'gemini_apps_plan_row.dart';
import 'gemini_monitoring_row.dart';
import 'provider_connection.dart';
import 'provider_connection_row.dart';
import 'provider_credential_store.dart';

typedef _PlanWindowCatalogue =
    ({List<AllowanceState> windows, Set<String> legacyIds});

/// Connection hub: plan/platform catalog, credentials, and auth flows.
class ProvidersScreen extends StatefulWidget {
  const ProvidersScreen({
    super.key,
    required this.credentialStore,
    required this.codexAccountService,
    required this.claudeAccountService,
    this.claudePlanPaused = claudePlanPausedInBuild,
    required this.onCredentialsChanged,
    required this.alertThresholds,
    required this.onAlertThresholdsChanged,
    this.cursorPlanSignIn,
    this.onSaveReportingCredential,
    this.foregroundReportingConnections = const {},
    this.onRefreshReportingConnection,
    this.geminiMonitoringAction,
    this.geminiAppsImport,
    this.onGeminiAppsChanged,
    this.onGeminiMonitoringChanged,
    this.reportingUpdates = const {},
    this.isSnapshotCurrent,
    this.savingConnections = const {},
    this.mockDataEnabled = false,
    this.demoDataEnabled = false,
    this.editConnection,
    this.revealConnection,
    this.onConnectionRevealed,
    this.onEditConnectionOpened,
    this.statuses = const {},
    this.snapshot,
    this.alertContextRevision = 0,
    required this.onRefresh,
  });

  final ProviderCredentialStore credentialStore;
  final GeminiMonitoringAction? geminiMonitoringAction;
  final GeminiAppsImport? geminiAppsImport;
  final Future<void> Function()? onGeminiAppsChanged;
  final VoidCallback? onGeminiMonitoringChanged;
  final Future<void> Function(ProviderConnectionId, CredentialChange)?
  onSaveReportingCredential;
  final Set<ProviderConnectionId> foregroundReportingConnections;
  final Future<void> Function(ProviderConnectionId)?
  onRefreshReportingConnection;
  final Map<ProviderConnectionId, ConnectionReportingUpdate> reportingUpdates;

  /// The repository's complete publication gate, including native atomic proof.
  final Future<bool> Function(DashboardSnapshot)? isSnapshotCurrent;
  final bool mockDataEnabled;

  /// Demo, like Mock data, checks no saved key.
  final bool demoDataEnabled;
  final Set<ProviderConnectionId> savingConnections;
  final ProviderConnectionId? editConnection;
  final ({ProviderConnectionId connection, int token})? revealConnection;
  final void Function(int token)? onConnectionRevealed;
  final VoidCallback? onEditConnectionOpened;
  final CodexAccountService codexAccountService;
  final ClaudeAccountService claudeAccountService;

  /// Replaces the Claude plan row with the information-only paused row.
  final bool claudePlanPaused;
  final VoidCallback onCredentialsChanged;
  final AlertThresholdPreferences? alertThresholds;
  final Future<void> Function(
    AlertThresholdPreferences Function(AlertThresholdPreferences current)
    update,
  )
  onAlertThresholdsChanged;

  /// Test seam; defaults to [CursorPlanSignInScreen.open].
  final CursorPlanSignIn? cursorPlanSignIn;

  /// What each family is reporting, worst account first. Only the order reads
  /// it: a tab for managing connections leads with the one asking to be
  /// managed. Empty until a snapshot lands.
  final Map<ProviderFamily, ProviderStatus> statuses;

  /// Usable, owned repository data; family status and watch selection cannot
  /// supply the connection's complete normalized Plan catalogue.
  final DashboardSnapshot? snapshot;
  final int alertContextRevision;

  /// Pull-to-refresh reload, shared with the app-bar action.
  final Future<void> Function() onRefresh;

  @override
  State<ProvidersScreen> createState() => _ProvidersScreenState();
}

class _ProvidersScreenState extends State<ProvidersScreen> {
  final Map<String, bool> _hasSecret = {};
  final _rowKeys = <ProviderConnectionId, GlobalKey>{};
  final _rowFocus = <ProviderConnectionId, FocusNode>{};
  final _initialRowReads = <Object>{};
  ({ProviderConnectionId connection, int token})? _pendingReveal;
  var _revealGeneration = 0;
  var _layoutRevision = 0;
  var _credentialsReady = false;
  var _revealQueued = false;
  int? _runningReveal;
  var _discoveryFromStart = true;

  @override
  void dispose() {
    ++_revealGeneration;
    _pendingReveal = null;
    _initialRowReads.clear();
    for (final node in _rowFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _scheduleReveal() {
    ++_revealGeneration;
    _pendingReveal = widget.revealConnection;
    _discoveryFromStart = true;
    _queueReveal();
  }

  // Rows register only their existing initial local read. Disposal retires the
  // same owner as completion, so a late result cannot wake a newer row instance.
  VoidCallback _registerInitialRowRead() {
    final owner = Object();
    _initialRowReads.add(owner);
    ++_layoutRevision;
    _queueReveal();
    return () {
      if (!mounted || !_initialRowReads.remove(owner)) return;
      ++_layoutRevision;
      _queueReveal();
    };
  }

  void _queueReveal() {
    if (!mounted || _pendingReveal == null || _revealQueued) return;
    _revealQueued = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _revealQueued = false;
      if (mounted) _settleReveal();
    });
    WidgetsBinding.instance.scheduleFrame();
  }

  Future<void> _revealLayout() {
    WidgetsBinding.instance.scheduleFrame();
    return WidgetsBinding.instance.endOfFrame;
  }

  Future<void> _settleReveal() async {
    final request = _pendingReveal;
    final generation = _revealGeneration;
    if (request == null || _runningReveal == generation) return;
    bool owned() =>
        mounted &&
        generation == _revealGeneration &&
        _pendingReveal == request &&
        widget.revealConnection == request;
    _runningReveal = generation;
    final startedRevision = _layoutRevision;
    try {
      // Screen publication can reorder families. Discover in that published
      // order before waiting for row-local reads, never for unbuilt rows.
      if (!_credentialsReady) return;
      var target = _rowKeys[request.connection]?.currentContext;
      while (owned() && target == null) {
        final controller = PrimaryScrollController.maybeOf(context);
        if (controller == null || controller.positions.length != 1) return;
        final position = controller.position;
        final offset =
            _discoveryFromStart
                ? position.minScrollExtent
                : (position.pixels + position.viewportDimension)
                    .clamp(position.minScrollExtent, position.maxScrollExtent)
                    .toDouble();
        if (!_discoveryFromStart && offset <= position.pixels) return;
        _discoveryFromStart = false;
        position.jumpTo(offset);
        await _revealLayout();
        if (!owned() ||
            !_credentialsReady ||
            startedRevision != _layoutRevision)
          return;
        target = _rowKeys[request.connection]?.currentContext;
      }
      if (!owned() || target == null || _initialRowReads.isNotEmpty) return;
      final revision = _layoutRevision;
      bool settled() =>
          owned() &&
          _credentialsReady &&
          revision == _layoutRevision &&
          _initialRowReads.isEmpty &&
          identical(target, _rowKeys[request.connection]?.currentContext);
      await Scrollable.ensureVisible(
        target,
        alignment: 0,
        duration: const Duration(milliseconds: 250),
      );
      await _revealLayout();
      if (!settled()) return;
      final row = target.findRenderObject();
      if (row is! RenderBox || !row.attached) return;
      final abstractViewport = RenderAbstractViewport.of(row);
      if (abstractViewport is! RenderBox) return;
      final viewport = abstractViewport as RenderBox;
      final position = Scrollable.of(target).position;
      Rect bounds() =>
          row.localToGlobal(Offset.zero, ancestor: viewport) & row.size;
      final before = bounds();
      final height = viewport.size.height;
      final oversized = before.height > height;
      final delta =
          oversized || before.top < 0
              ? before.top
              : before.bottom > height
              ? before.bottom - height
              : 0.0;
      if (delta.abs() > 0.5) {
        position.jumpTo(
          (position.pixels + delta)
              .clamp(position.minScrollExtent, position.maxScrollExtent)
              .toDouble(),
        );
      }
      await _revealLayout();
      if (!settled() || !row.attached || !viewport.attached) return;
      final after = bounds();
      if (oversized
          ? after.top.abs() > 0.5
          : after.top < -0.5 || after.bottom > viewport.size.height + 0.5) {
        return;
      }
      _pendingReveal = null;
      _rowFocus[request.connection]?.requestFocus();
      widget.onConnectionRevealed?.call(request.token);
    } finally {
      if (_runningReveal == generation) _runningReveal = null;
      // Only a real read/layout publication resumes unfinished work.
      if (owned() && startedRevision != _layoutRevision) _queueReveal();
    }
  }

  final Map<String, String?> _labels = {};
  final _readFailures = <String>{};
  final _currentUpdates = <ProviderConnectionId, ConnectionReportingUpdate>{};
  var _readRevision = 0;
  ProviderConnectionId? _openingConnection;
  final _saving = <ProviderConnectionId>{};
  ProviderConnectionId? _alertConnection;
  ValueNotifier<_PlanWindowCatalogue>? _alertWindows;

  /// Connections authorized by a pasted secret, in catalog order.
  static final _secretConnections = providerConnectionCatalog()
      .where((connection) => connection.secretHint != null)
      .map((connection) => connection.id)
      .toList(growable: false);

  @override
  void initState() {
    super.initState();
    _loadCredentialState();
    _scheduleReveal();
  }

  @override
  void didUpdateWidget(ProvidersScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_alertConnection case final connection?) {
      final windows = _alertWindows;
      final catalogue = _planWindows(connection);
      // The modal is a separate route; notify after the host's build completes.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && identical(windows, _alertWindows)) {
          windows?.value = catalogue;
        }
      });
    }
    if (!identical(oldWidget.reportingUpdates, widget.reportingUpdates) ||
        oldWidget.credentialStore != widget.credentialStore) {
      _currentUpdates.removeWhere(
        (id, update) => !identical(widget.reportingUpdates[id], update),
      );
      _loadCredentialState();
    }
    if (oldWidget.revealConnection != widget.revealConnection) {
      _scheduleReveal();
    } else if (_pendingReveal != null) {
      _discoveryFromStart = true;
      ++_layoutRevision;
      _queueReveal();
    }
    if (oldWidget.editConnection != widget.editConnection) {
      _openingConnection = null;
      _scheduleEditor();
    }
  }

  Future<void> _loadCredentialState() async {
    final revision = ++_readRevision;
    _credentialsReady = false;
    ++_layoutRevision;
    final secrets = <String, bool>{};
    final labels = <String, String?>{};
    final failures = <String>{};
    final updates = <ProviderConnectionId, ConnectionReportingUpdate>{};
    for (final id in _secretConnections) {
      final store = widget.credentialStore;
      final access =
          store is VersionedProviderCredentialStore
              ? (store as VersionedProviderCredentialStore).credentialAccess(id)
              : null;
      try {
        // Keep only presence and nonsecret proof; never put a saved value in UI state.
        secrets[id.storageKey] =
            access == null
                ? await store.readSecret(id) != null
                : await access.read() != null;
        final update = widget.reportingUpdates[id];
        final version = update?.credentialVersion;
        if (update != null &&
            secrets[id.storageKey]! &&
            version != null &&
            access != null &&
            await access.isCurrent(version)) {
          updates[id] = update;
        }
      } catch (_) {
        failures.add(id.storageKey);
        secrets[id.storageKey] = false;
      }
      try {
        labels[id.storageKey] = await store.readLabel(id);
      } catch (_) {
        labels[id.storageKey] = _labels[id.storageKey];
      }
    }
    await pruneUnverifiedReportingUpdates(
      updates,
      (proof) async => await widget.isSnapshotCurrent?.call(proof) == true,
    );
    if (!mounted || revision != _readRevision) return;
    setState(() {
      _credentialsReady = true;
      // A newer catalogue publication replaces an unfinished traversal: its
      // target may now be behind the previous offset. Row-local completion
      // alone never restarts the bounded start-to-end search.
      _discoveryFromStart = true;
      ++_layoutRevision;
      _hasSecret
        ..clear()
        ..addAll(secrets);
      _labels
        ..clear()
        ..addAll(labels);
      _readFailures
        ..clear()
        ..addAll(failures);
      _currentUpdates
        ..clear()
        ..addAll(updates);
    });
    _queueReveal();
    _scheduleEditor();
  }

  void _scheduleEditor() {
    final id = widget.editConnection;
    if (id == null ||
        _openingConnection == id ||
        !_hasSecret.containsKey(id.storageKey))
      return;
    _openingConnection = id;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      widget.onEditConnectionOpened?.call();
      final connection = providerConnectionCatalog(
        platformLabels: _labels,
      ).firstWhere((entry) => entry.id == id);
      _editSecret(connection);
    });
  }

  Future<void> _editSecret(ProviderConnection connection) async {
    final id = connection.id;
    final allowLabel = id.kind == ConnectionKind.platform;
    final key = id.storageKey;
    final change = await showDialog<CredentialChange>(
      context: context,
      builder:
          (context) => CredentialDialog(
            title: '${providerFamilyLabel(id.provider)} · ${connection.title}',
            hint: connection.secretHint!,
            allowLabel: allowLabel,
            hasCredential:
                (_hasSecret[key] ?? false) || _readFailures.contains(key),
            initialLabel: _labels[key],
            guidance: connection.credentialGuidance,
            valueValidator: connection.secretValidator,
            scopeLabel: connection.credentialScopeLabel,
          ),
    );
    if (change == null) {
      return;
    }

    final save = widget.onSaveReportingCredential;
    if (save != null) {
      if (mounted) setState(() => _saving.add(id));
      await save(id, change);
      if (mounted) {
        setState(() => _saving.remove(id));
        await _loadCredentialState();
      }
      return;
    }
    try {
      if (change.remove) {
        await widget.credentialStore.deleteSecret(id);
        widget.onCredentialsChanged();
      } else if (change.updateLabelOnly) {
        await widget.credentialStore.writeLabel(id, change.label);
      } else {
        await widget.credentialStore.writeSecret(id, change.value!);
        widget.onCredentialsChanged();
        if (allowLabel) {
          await widget.credentialStore.writeLabel(id, change.label);
        }
      }
      if (!mounted) {
        return;
      }
      setState(() {
        _hasSecret[key] = !change.remove;
        _labels[key] = change.remove ? null : change.label;
      });
      await _loadCredentialState();
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not update credential')),
        );
      }
    }
  }

  void _showMessage(String message) {
    ScaffoldMessenger.of(
      context,
    ).showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _editConnectionAlerts(ProviderConnection connection) async {
    final revision = widget.alertContextRevision;
    final store = widget.credentialStore;
    final snapshot = widget.snapshot;
    final thresholds = widget.alertThresholds?.forConnection(connection.id);
    if (thresholds == null) {
      _showMessage('Could not update alert thresholds');
      return;
    }
    final declaration = PhoneLiveBindings.budgetDeclarations.forSource(
      connection.id.storageKey,
    );
    if (declaration == null) return;
    final periods = declaration.periods;
    final windows = ValueNotifier(_planWindows(connection.id));
    _alertConnection = connection.id;
    _alertWindows = windows;
    ConnectionAlertThresholds? saved;
    try {
      saved = await showDialog<ConnectionAlertThresholds>(
        context: context,
        builder:
            (context) => ValueListenableBuilder<_PlanWindowCatalogue>(
              valueListenable: windows,
              builder:
                  (_, catalogue, _) => ConnectionAlertsDialog(
                    connectionTitle: connection.sourceTitle,
                    connection: connection.id,
                    thresholds: thresholds,
                    declaration: declaration,
                    planWindows: catalogue.windows,
                    legacyPlanWindowIds: catalogue.legacyIds,
                  ),
            ),
      );
    } finally {
      _alertConnection = null;
      _alertWindows = null;
      windows.dispose();
    }
    if (saved == null || !mounted) {
      return;
    }
    final result = saved;
    if (snapshot != null && widget.isSnapshotCurrent != null) {
      try {
        if (!await widget.isSnapshotCurrent!(snapshot)) {
          if (mounted)
            _showMessage('Connection changed. Reopen alert thresholds.');
          return;
        }
      } catch (_) {
        if (mounted) _showMessage('Could not update alert thresholds');
        return;
      }
    }
    if (!mounted) return;
    await _saveAlertThresholds((current) {
      if (!mounted ||
          revision != widget.alertContextRevision ||
          !identical(store, widget.credentialStore)) {
        throw StateError('Connection changed during alert editing');
      }
      final latest = current.forConnection(connection.id);
      var next = latest;
      if (declaration.supportsPlanAllowances ||
          declaration.supportsPurchasedAllowances) {
        if (!latest.samePlanAlerts(thresholds)) {
          throw StateError('Plan alerts changed during editing');
        }
        next = next.copyWith(
          plan: declaration.supportsPlanAllowances ? result.plan : latest.plan,
          planWindows:
              declaration.supportsPlanAllowances
                  ? result.planWindows
                  : latest.planWindows,
          purchased:
              declaration.supportsPurchasedAllowances
                  ? result.purchased
                  : latest.purchased,
        );
      }
      // Only declared periods take edits; hidden thresholds keep their rules.
      if (periods.isNotEmpty) {
        if (!latest.sameBudgetAlerts(thresholds)) {
          throw StateError('Budget alerts changed during editing');
        }
        next = withDeclaredBudgetAlerts(next, result, periods);
      }
      return current.withConnection(connection.id, next);
    });
  }

  _PlanWindowCatalogue _planWindows(ProviderConnectionId connection) {
    final declarations = PhoneLiveBindings.budgetDeclarations;
    final windows = <AllowanceState>[];
    final legacyIds = <String>{};
    for (final account in widget.snapshot?.accounts ?? <ProviderSnapshot>[]) {
      if (_connectionKey(account) != connection.storageKey) continue;
      for (final allowance in declarations.allowancesOf(account)) {
        if (allowance.source != AllowanceSource.plan) continue;
        windows.add(allowance);
        if (declarations.displaysLegacyReadings(account)) {
          legacyIds.add(allowance.id);
        }
      }
    }
    return (windows: windows, legacyIds: legacyIds);
  }

  /// The budget periods [connection]'s source declares.
  List<String> _budgetPeriods(ProviderConnectionId connection) =>
      PhoneLiveBindings.budgetDeclarations.periodsOf(connection.storageKey);

  // Keep the historical alert route for legacy snapshots.
  String? _connectionKey(ProviderSnapshot account) =>
      ProviderConnectionId.alertKey(account.provider, account.connection);

  Future<void> _editConnectionBudget(ProviderConnection connection) async {
    final revision = widget.alertContextRevision;
    final store = widget.credentialStore;
    final budget = widget.alertThresholds?.forConnection(connection.id).budget;
    if (budget == null) {
      _showMessage('Could not update alert thresholds');
      return;
    }
    final saved = await showDialog<ConnectionBudget>(
      context: context,
      builder:
          (context) => ConnectionBudgetDialog(
            connectionTitle: connection.sourceTitle,
            budget: budget,
            budgetPeriods: _budgetPeriods(connection.id),
          ),
    );
    if (saved == null || !mounted) {
      return;
    }
    await _saveAlertThresholds((current) {
      final latest = current.forConnection(connection.id);
      if (!mounted ||
          revision != widget.alertContextRevision ||
          !identical(store, widget.credentialStore) ||
          !latest.budget.sameLimits(budget)) {
        throw StateError('Budget limits changed during editing');
      }
      return current.withConnection(
        connection.id,
        latest.copyWith(budget: saved),
      );
    });
  }

  Future<void> _saveAlertThresholds(
    AlertThresholdPreferences Function(AlertThresholdPreferences current) edit,
  ) async {
    try {
      await widget.onAlertThresholdsChanged(edit);
    } catch (_) {
      if (mounted) {
        _showMessage('Could not update alert thresholds');
      }
    }
  }

  /// Binds [_rowControls] to one connection so extracted rows can reuse it.
  ConnectionRowControlsBuilder _controlsBuilderFor(
    ProviderConnection connection,
  ) {
    return ({List<Widget> leading = const [], required Widget status}) =>
        _rowControls(connection: connection, leading: leading, status: status);
  }

  ConnectionRowControls _rowControls({
    required ProviderConnection connection,
    required Widget status,
    List<Widget> leading = const [],
  }) {
    final declaration = PhoneLiveBindings.budgetDeclarations.forSource(
      connection.id.storageKey,
    );
    final periods = declaration?.periods ?? const [];
    final offersPlan = declaration?.supportsPlanAllowances ?? false;
    final offersPurchased = declaration?.supportsPurchasedAllowances ?? false;
    final saved = widget.alertThresholds?.forConnection(connection.id);
    final legacyIds =
        offersPlan && saved?.planWindows.isNotEmpty == true
            ? _planWindows(connection.id).legacyIds
            : const <String>{};
    final settings =
        saved == null
            ? null
            : declaredBudgetRules(saved, periods).copyWith(
              plan: offersPlan ? saved.plan : const AlertPercentThreshold(),
              planWindows: {
                if (offersPlan)
                  for (final entry in saved.planWindows.entries)
                    if (declaration?.supportsAllowance(
                              AllowanceSource.plan,
                              entry.key,
                            ) ==
                            true ||
                        legacyIds.contains(entry.key))
                      entry.key: entry.value,
              },
              purchased:
                  offersPurchased
                      ? saved.purchased
                      : const AlertPercentThreshold(),
            );
    // Only a source that declares budget periods can be held to a limit.
    final offersBudget = periods.isNotEmpty;
    final offersAlerts = offersBudget || offersPlan || offersPurchased;

    return (
      actions: [
        ...leading,
        if (offersBudget)
          IconButton(
            tooltip: 'Budget limits',
            onPressed: () => _editConnectionBudget(connection),
            icon: Icon(
              settings?.budget.isEmpty == false
                  ? Icons.savings
                  : Icons.savings_outlined,
            ),
          ),
        if (offersAlerts)
          IconButton(
            tooltip: 'Alert thresholds',
            onPressed: () => _editConnectionAlerts(connection),
            icon: Icon(
              settings?.hasAlertRules == true
                  ? Icons.notifications_active_outlined
                  : Icons.notifications_none_outlined,
            ),
          ),
      ],
      status: status,
    );
  }

  Widget _connectionRow(ProviderConnection connection) {
    if (connection.id == ProviderConnections.codexPlan) {
      return CodexAccountRow(
        onInitialRead: _registerInitialRowRead,
        connection: connection,
        accountService: widget.codexAccountService,
        onCredentialsChanged: widget.onCredentialsChanged,
        buildControls: _controlsBuilderFor(connection),
      );
    }
    if (connection.id == ProviderConnections.claudePlan &&
        widget.claudePlanPaused) {
      return PausedClaudePlanRow(connection: connection);
    }
    if (connection.id == ProviderConnections.claudePlan) {
      return ClaudeAccountRow(
        onInitialRead: _registerInitialRowRead,
        connection: connection,
        accountService: widget.claudeAccountService,
        credentialStore: widget.credentialStore,
        onCredentialsChanged: widget.onCredentialsChanged,
        onPastedSecretCleared:
            () => setState(() {
              _hasSecret[ProviderConnections.claudePlan.storageKey] = false;
            }),
        buildControls: _controlsBuilderFor(connection),
      );
    }
    if (connection.id == ProviderConnections.cursorPlan) {
      return CursorPlanRow(
        onInitialRead: _registerInitialRowRead,
        connection: connection,
        credentialStore: widget.credentialStore,
        onCredentialsChanged: widget.onCredentialsChanged,
        signIn: widget.cursorPlanSignIn,
        buildControls: _controlsBuilderFor(connection),
      );
    }

    final hint = connection.secretHint;
    if (hint == null) {
      return const SizedBox.shrink();
    }

    final hasSecret = _hasSecret[connection.id.storageKey];
    final update = _currentUpdates[connection.id];
    final outcome = update?.outcome;
    final readFailed = _readFailures.contains(connection.id.storageKey);
    final synthetic = widget.mockDataEnabled || widget.demoDataEnabled;
    final foreground = widget.foregroundReportingConnections.contains(
      connection.id,
    );
    final saving =
        _saving.contains(connection.id) ||
        widget.savingConnections.contains(connection.id);
    final checking =
        update?.checking == true || (foreground && saving && !synthetic);
    final refresh = widget.onRefreshReportingConnection;
    final syntheticMode = widget.demoDataEnabled ? 'Demo mode' : 'Mock data';
    final status =
        readFailed
            ? 'Could not read saved key'
            : hasSecret == true && synthetic
            ? 'Not verified'
            : checking
            ? 'Checking…'
            : hasSecret != true
            ? 'Not connected'
            : outcome != null &&
                outcome.freshness == ReportingOutcomeFreshness.current &&
                (outcome.source == ReportingOutcomeSource.live ||
                    (outcome.connection ==
                            ProviderConnections.anthropicPlatform &&
                        outcome.source == ReportingOutcomeSource.local &&
                        outcome.category ==
                            ReportingOutcomeCategory.authenticationRejected))
            ? outcome.label
            : 'Not verified';
    final supporting =
        readFailed
            ? 'Edit or remove the saved key to try again.'
            : hasSecret == true && synthetic
            ? 'Key not checked while $syntheticMode is on.'
            : outcome?.failed == true
            ? '${outcome!.connectionLabel}\n${outcome.supportingCopy}'
            : null;
    final controls = _rowControls(
      connection: connection,
      leading: [
        if (foreground && refresh != null && hasSecret == true && !synthetic)
          IconButton(
            tooltip: 'Refresh',
            onPressed: checking ? null : () => refresh(connection.id),
            icon: const Icon(Icons.refresh),
          ),
      ],
      status:
          hasSecret == null
              ? const RowProgress()
              : checking && !synthetic
              ? const Wrap(
                spacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [RowProgress(), Text('Checking…')],
              )
              : Text(status),
    );
    return ProviderConnectionRow(
      icon:
          connection.id.kind == ConnectionKind.plan
              ? Icons.account_circle_outlined
              : Icons.key_outlined,
      title: connection.listTitle,
      subtitle:
          connection.displayName == null
              ? connection.listSubtitle
              : '${providerFamilyLabel(connection.id.provider)} · ${connection.title}\n${connection.listSubtitle}',
      supportingText: supporting,
      status: controls.status,
      actions: controls.actions,
      onTap:
          hasSecret == null || checking || saving
              ? null
              : () => _editSecret(connection),
    );
  }

  /// Families in the order this tab declares: the ones asking for attention
  /// first, the ones with no credential last, ties broken by a stable name.
  ///
  /// Rows inside a card keep their plan-then-platform layout — that pairing is
  /// how the card reads, not an order to sort.
  int _compareFamilies(ProviderFamily left, ProviderFamily right) {
    final connectedCmp = (_isConnected(right) ? 1 : 0).compareTo(
      _isConnected(left) ? 1 : 0,
    );
    if (connectedCmp != 0) {
      return connectedCmp;
    }
    final statusCmp = compareByStatus(_statusOf(left), _statusOf(right));
    if (statusCmp != 0) {
      return statusCmp;
    }
    // The enum name, not the label: renaming OpenAI must not move its card.
    return left.name.compareTo(right.name);
  }

  /// Reporting accounts, or a stored secret no poll has used yet.
  ///
  /// A subscription signed in through its account service never reaches
  /// [_hasSecret] — only pasted secrets do — but it does reach the snapshot,
  /// and a family with accounts in the snapshot is a family that is connected.
  bool _isConnected(ProviderFamily family) {
    return widget.statuses.containsKey(family) ||
        _hasSecret.entries.any(
          (entry) =>
              entry.value &&
              ProviderConnectionId.fromStorageKey(entry.key)?.provider ==
                  family,
        );
  }

  ProviderStatus _statusOf(ProviderFamily family) {
    return widget.statuses[family] ?? ProviderStatus.unknown;
  }

  @override
  Widget build(BuildContext context) {
    final actionRows =
        <ProviderConnectionId, Widget Function(ProviderConnection)>{
          if ((widget.geminiAppsImport, widget.onGeminiAppsChanged) case (
            final action?,
            final onChanged?,
          ))
            ProviderConnectionId.googleGeminiAppsPlan:
                (connection) => GeminiAppsPlanRow(
                  connection: connection,
                  action: action,
                  buildControls: _controlsBuilderFor(connection),
                  onChanged: onChanged,
                  onInitialRead: _registerInitialRowRead,
                ),
          if ((widget.geminiMonitoringAction, widget.onGeminiMonitoringChanged)
              case (final action?, final onChanged?))
            GeminiMonitoringConnection.source:
                (connection) => GeminiMonitoringRow(
                  connection: connection,
                  readBinding: action.readBinding,
                  bindingChanges: action.bindingChanges,
                  onAction: action.invoke,
                  onDisconnect: action.disconnect,
                  onReportChanged: onChanged,
                  onInitialRead: _registerInitialRowRead,
                ),
        };
    final catalog = providerConnectionCatalog(
      platformLabels: _labels,
    ).where((row) => !row.requiresAction || actionRows.containsKey(row.id));
    final families =
        catalog.map((entry) => entry.id.provider).toSet().toList()
          ..sort(_compareFamilies);

    return PullToRefreshList(
      onRefresh: widget.onRefresh,
      children: [
        if (widget.alertThresholds == null)
          const Card(
            child: ListTile(
              leading: Icon(Icons.info_outline),
              title: Text('Alert thresholds and budget limits unavailable'),
            ),
          ),
        for (final provider in families) ...[
          Card(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _ProviderSectionHeader(title: providerFamilyLabel(provider)),
                for (final (index, connection)
                    in (catalog
                            .where((entry) => entry.id.provider == provider)
                            .toList()
                          ..sort((left, right) {
                            final kind = left.id.kind.index.compareTo(
                              right.id.kind.index,
                            );
                            return kind != 0
                                ? kind
                                : left.id.index.compareTo(right.id.index);
                          }))
                        .indexed) ...[
                  if (index != 0) const Divider(height: 1),
                  Focus(
                    key: _rowKeys.putIfAbsent(connection.id, GlobalKey.new),
                    focusNode: _rowFocus.putIfAbsent(
                      connection.id,
                      FocusNode.new,
                    ),
                    child:
                        actionRows[connection.id]?.call(connection) ??
                        _connectionRow(connection),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 16),
        ],
      ],
    );
  }
}

class _ProviderSectionHeader extends StatelessWidget {
  const _ProviderSectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 14, 16, 6),
      child: Text(title, style: Theme.of(context).textTheme.titleMedium),
    );
  }
}

/// Compact preview of what the next watch payload would carry as rings.
