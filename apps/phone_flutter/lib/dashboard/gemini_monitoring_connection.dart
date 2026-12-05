import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:ward_pulse_bindings/ward_pulse_bindings.dart';

import '../providers/connection_lifecycle.dart';
import '../providers/gemini_monitoring_row.dart';
import '../providers/provider_connection.dart';
import '../providers/provider_credential_store.dart';
import '../providers/scoped_reporting_credential.dart';
import '../sync/automatic_poll.dart';
import '../sync/data_mode.dart';
import '../sync/foreground_activity.dart';
import '../sync/gemini_monitoring.dart';
import '../sync/provider_sync_logger.dart';
import 'connection_snapshot_cache.dart';
import 'dashboard_load.dart';
import 'dashboard_models.dart';
import 'dashboard_repository.dart';
import 'merging_connection_repository.dart';

const geminiMonitoringScope = 'https://www.googleapis.com/auth/monitoring.read';
const _emailScope = 'https://www.googleapis.com/auth/userinfo.email';
const _grantedScopes = {geminiMonitoringScope, 'openid', 'email', _emailScope};

final class GeminiMonitoringConsent {
  const GeminiMonitoringConsent({
    required this.actionId,
    required this.activityTicket,
    required this.generation,
    required this.expected,
    required this.expectedMode,
    required this.projectId,
    required this.confirmActivity,
    required this.confirmAccount,
    this.accountId,
  });

  final String actionId;
  final String activityTicket;
  final int generation;
  final CredentialVersion expected;
  final String expectedMode;
  final String projectId;
  final String? accountId;
  final Future<void> Function(String ticket) confirmActivity;
  final Future<bool> Function(String accountId, String ticket) confirmAccount;
}

final class GeminiMonitoringGrant {
  const GeminiMonitoringGrant({
    required this.request,
    required this.accountId,
    required this.scopes,
    required this.accessToken,
    required this.activityTicket,
  });

  final GeminiMonitoringConsent request;
  final String accountId;
  final Set<String> scopes;
  final String accessToken;
  final String activityTicket;
}

typedef GeminiMonitoringAuthorizer =
    Future<GeminiMonitoringGrant?> Function(GeminiMonitoringConsent request);

final class MethodChannelGeminiMonitoringAuthorizer {
  const MethodChannelGeminiMonitoringAuthorizer();

  static const _channel = MethodChannel(
    'app.wardpulse/gemini_monitoring_authorization',
  );

  Future<GeminiMonitoringGrant?> authorize(
    GeminiMonitoringConsent request,
  ) async {
    try {
      final picked = await _channel.invokeMapMethod<String, Object?>('begin', {
        'action': request.actionId,
        'generation': request.generation,
        'expected': {
          ...request.expected.values,
          'reconnectMode': request.expectedMode,
        },
        'activityTicket': request.activityTicket,
        'projectId': request.projectId,
        'accountId': request.accountId,
      });
      if (picked == null) return null;
      await _checkFailure(picked, request);
      if (picked
          case {
            'accountId': final String account,
            'projectId': final String project,
            'activityTicket': final String ticket,
          }
          when project == request.projectId &&
              (request.accountId == null || request.accountId == account)) {
        if (!await request.confirmAccount(account, ticket)) return null;

        final grant = await _channel.invokeMapMethod<String, Object?>(
          'authorize',
          request.actionId,
        );
        if (grant == null) return null;
        await _checkFailure(grant, request);
        if (grant
            case {
              'accountId': final String authorized,
              'projectId': final String authorizedProject,
              'activityTicket': final String freshTicket,
              'scopes': final List<Object?> scopes,
              'accessToken': final String token,
            }
            when authorized == account &&
                authorizedProject == project &&
                scopes.every((scope) => scope is String)) {
          return GeminiMonitoringGrant(
            request: request,
            accountId: account,
            scopes: scopes.cast<String>().toSet(),
            accessToken: token,
            activityTicket: freshTicket,
          );
        }
      }
      throw const GeminiMonitoringUnavailable();
    } on PlatformException {
      throw const GeminiMonitoringUnavailable();
    }
  }

  Future<void> _checkFailure(
    Map<String, Object?> reply,
    GeminiMonitoringConsent request,
  ) async {
    if (reply case {
      'failure': final String failure,
      'activityTicket': final String ticket,
    }) {
      await request.confirmActivity(ticket);
      if (failure == 'account_missing') {
        throw const GeminiMonitoringUnavailable(
          'Google account missing. Reconnect Gemini API.',
        );
      }
      if (failure == 'account_permission_denied') {
        throw const GeminiMonitoringUnavailable(
          'Allow account access to refresh Gemini API.',
        );
      }
      throw const GeminiMonitoringUnavailable();
    }
  }

  Future<void> cancel(String action) =>
      _channel.invokeMethod<void>('cancel', action);
}

final class GeminiMonitoringAction extends Action<GeminiMonitoringIntent> {
  GeminiMonitoringAction._(this._connection);

  final GeminiMonitoringConnection _connection;

  Listenable get bindingChanges => _connection._bindingChanges;

  /// Observes the result future returned to the Providers row.
  @visibleForTesting
  ValueChanged<Future<DashboardSnapshot>>? onInvocation;

  Future<GeminiMonitoringBinding> readBinding() => _connection._readBinding();

  Future<void> cancelPending() => _connection._cancelPending();

  Future<void> disconnect(VoidCallback onRetired) =>
      _connection._disconnect(onRetired);

  @override
  Future<DashboardSnapshot> invoke(
    GeminiMonitoringIntent? intent, {
    VoidCallback? onSelectionCommitted,
    GeminiReportFeedback? onReport,
    ValueChanged<GeminiMonitoringUnavailable>? onFailure,
  }) {
    final result = _connection._run(
      intent,
      onSelectionCommitted,
      onReport,
      onFailure,
    );
    onInvocation?.call(result);
    return result;
  }
}

/// The explicit Providers route. Other readers use [cachedRepository].
final class GeminiMonitoringConnection {
  GeminiMonitoringConnection({
    required SecureProviderCredentialStore credentialStore,
    required ConnectionSnapshotCache cache,
    required GeminiMonitoringAuthorizer authorize,
    Future<void> Function(String action)? cancelAuthorization,
    required DataModeAuthority modeAuthority,
    ForegroundActivity activity = const MethodChannelForegroundActivity(),
    GeminiMonitoringClient? client,
  }) : _credentialStore = credentialStore,
       _access = credentialStore.credentialAccess(source)!,
       _cache = cache,
       _authorize = authorize,
       _cancelAuthorization = cancelAuthorization,
       _modeAuthority = modeAuthority,
       _activity = activity,
       _client = client ?? GeminiMonitoringClient();

  static const source = ProviderConnectionId.googleGeminiApiPlatform;
  static const _logger = DeveloperProviderSyncLogger();
  static var _nextAction = 0;

  static DashboardRepository cachedRepository({
    required SecureProviderCredentialStore credentialStore,
    required ConnectionSnapshotCache cache,
    required DashboardRepository fallback,
  }) => MergingConnectionRepository(
    connection: source,
    credentialStore: credentialStore,
    cache: cache,
    cacheOnly: true,
    normalizeReport: normalizeGeminiApiPlatformReportJson,
    mapError: (error) => mapReportingError(error, _logger),
    fallback: fallback,
  );

  final SecureProviderCredentialStore _credentialStore;
  final ConnectionCredentialStorage _access;
  final ConnectionSnapshotCache _cache;
  final GeminiMonitoringAuthorizer _authorize;
  final Future<void> Function(String action)? _cancelAuthorization;
  final DataModeAuthority _modeAuthority;
  final ForegroundActivity _activity;
  final GeminiMonitoringClient _client;

  late final action = GeminiMonitoringAction._(this);
  final _bindingChanges = ValueNotifier(0);
  _MonitoringAttempt? _pending;
  var _disconnecting = false;

  Future<GeminiMonitoringBinding> _readBinding() async {
    final saved = await _access.read();
    if (saved == null) return GeminiMonitoringBinding.unbound;
    return _MonitoringSelection.decode(saved.value)?.subject != null
        ? GeminiMonitoringBinding.verified
        : GeminiMonitoringBinding.saved;
  }

  Future<void> _release(_MonitoringAttempt? attempt) async {
    if (attempt == null) return;
    try {
      await _cancelAuthorization?.call(attempt.id);
    } on MissingPluginException {
      // Detaching the Activity also retires its native transaction.
    } finally {
      try {
        final ticket = attempt.ticket ?? await attempt.openingTicket;
        if (ticket != null) await _activity.end(ticket);
      } on MissingPluginException {
        // Detaching the Activity also retires its ticket.
      }
    }
  }

  Future<void> _cancelPending() {
    final previous = _pending;
    _pending = null;
    return _release(previous);
  }

  Future<void> _disconnect(VoidCallback onRetired) async {
    if (_disconnecting) return;
    _disconnecting = true;
    try {
      await _cancelPending();
      final mode = await _modeAuthority.begin();
      if (!mode.allowsLiveWork ||
          !await mode.guard(
            () => _credentialStore.deleteSecret(
              source,
              onRetired: (_) {
                _bindingChanges.value++;
                onRetired();
              },
            ),
          )) {
        throw const GeminiMonitoringCancelled();
      }
    } finally {
      _disconnecting = false;
    }
  }

  Future<DashboardSnapshot> _run(
    GeminiMonitoringIntent? receipt,
    VoidCallback? onSelectionCommitted,
    GeminiReportFeedback? onReport,
    ValueChanged<GeminiMonitoringUnavailable>? onFailure,
  ) async {
    final intent = receipt?.consume(
      allowTestReceipt: _activity is! MethodChannelForegroundActivity,
    );
    if (intent == null ||
        AutomaticPollContext.current != null ||
        DataModeOperation.current != null) {
      throw const GeminiMonitoringUnavailable();
    }
    if (_disconnecting) throw const GeminiMonitoringCancelled();

    final project = intent.projectId;
    if (project != null && !isGeminiProjectId(project)) {
      throw const GeminiMonitoringUnavailable(
        'Enter a valid Google Cloud project ID.',
      );
    }
    final previous = _pending;
    final attempt = _pending = _MonitoringAttempt('gemini-${++_nextAction}');
    try {
      await _release(previous);
      _confirmAction(attempt);
      final opening = attempt.openingTicket = _activity.begin();
      final ticket = attempt.ticket = await opening;
      _confirmAction(attempt);
      if (ticket == null) throw const GeminiMonitoringUnavailable();
      final mode = await _modeAuthority.begin();
      if (!mode.allowsLiveWork) throw const GeminiMonitoringCancelled();
      return await mode.run(
        () => _read(
          attempt,
          mode,
          intent,
          onSelectionCommitted,
          onReport,
          onFailure,
        ),
      );
    } on ForegroundActivityRetired {
      throw const GeminiMonitoringCancelled();
    } on DataModeRetired {
      throw const GeminiMonitoringCancelled();
    } on ConnectionFetchRetired {
      throw const GeminiMonitoringCancelled();
    } finally {
      if (identical(_pending, attempt)) _pending = null;
      await _release(attempt);
    }
  }

  void _confirmAction(_MonitoringAttempt attempt) {
    if (!identical(_pending, attempt)) throw const GeminiMonitoringCancelled();
  }

  Future<DashboardSnapshot> _read(
    _MonitoringAttempt attempt,
    DataModeOperation mode,
    GeminiMonitoringTap intent,
    VoidCallback? onSelectionCommitted,
    GeminiReportFeedback? onReport,
    ValueChanged<GeminiMonitoringUnavailable>? onFailure,
  ) async {
    ForegroundActivityProof proof() {
      final ticket = attempt.ticket!;
      return ForegroundActivityProof(ticket, () => _activity.isCurrent(ticket));
    }

    Future<void> confirmActionAndMode() async {
      if (!await mode.isCurrent()) throw DataModeRetired();
      _confirmAction(attempt);
    }

    await confirmActionAndMode();
    await proof().confirm();
    final saved = await _access.read();
    final selection =
        saved == null ? null : _MonitoringSelection.decode(saved.value);
    final setup = intent.projectId != null;
    final project = intent.projectId ?? selection?.projectId;

    var expected = saved?.version;
    var expectedMode = 'active';
    if (expected == null) {
      await _access.observeLifecycle((mode, version) {
        if (mode == 'deleted' || mode == 'pending') {
          expected = version;
          expectedMode = mode;
        }
      });
    }
    final before = expected;
    if (before == null) throw ConnectionFetchRetired(source.storageKey);

    Future<void> confirmSelection(
      CredentialVersion version,
      String state,
    ) async {
      await confirmActionAndMode();
      final activity = proof();
      await activity.confirm();
      if (!await _access.admitForegroundSelection(
        version,
        mode: state,
        generation: mode.generation,
        activity: activity,
      )) {
        throw ConnectionFetchRetired(source.storageKey);
      }
      _confirmAction(attempt);
    }

    await confirmSelection(before, expectedMode);
    var feedbackOwner = (version: before, state: expectedMode);
    final DashboardSnapshot snapshot;
    var updated = false;
    try {
      if (project == null || (!setup && selection?.subject == null)) {
        throw const GeminiMonitoringUnavailable(
          'Reconnect Gemini API to verify the Google account.',
        );
      }
      String? confirmedAccount;
      final request = GeminiMonitoringConsent(
        actionId: attempt.id,
        activityTicket: attempt.ticket!,
        generation: mode.generation,
        expected: before,
        expectedMode: expectedMode,
        projectId: project,
        accountId: setup ? intent.testAccountId : selection!.accountId,
        confirmActivity: (ticket) {
          attempt.ticket = ticket;
          return confirmSelection(before, expectedMode);
        },
        confirmAccount: (account, ticket) async {
          attempt.ticket = ticket;
          await confirmSelection(before, expectedMode);
          final confirmed =
              setup
                  ? await intent.confirmAccount(account, project)
                  : account == selection!.accountId;
          if (confirmed) {
            await confirmSelection(before, expectedMode);
            confirmedAccount = account;
          }
          return confirmed;
        },
      );
      final GeminiMonitoringGrant? grant;
      try {
        grant = await _authorize(request);
      } finally {
        await confirmActionAndMode();
      }
      if (grant == null) throw const GeminiMonitoringCancelled();
      attempt.ticket = grant.activityTicket;
      await confirmSelection(before, expectedMode);

      if (!identical(grant.request, request) ||
          grant.accountId != confirmedAccount ||
          !grant.scopes.containsAll({geminiMonitoringScope, 'openid'}) ||
          !(grant.scopes.contains('email') ||
              grant.scopes.contains(_emailScope)) ||
          !_grantedScopes.containsAll(grant.scopes) ||
          !ScopedReportingCredential.isValidValue(grant.accessToken)) {
        throw const GeminiMonitoringUnavailable();
      }
      final accessToken = grant.accessToken;
      final subject = await _client.verifyAccount(
        accountId: grant.accountId,
        accessToken: accessToken,
        confirmCurrent: () => confirmSelection(before, expectedMode),
      );
      if (!setup && subject != selection!.subject) {
        throw const GeminiMonitoringUnavailable(
          'Google account changed. Reconnect Gemini API.',
        );
      }
      final encoded =
          setup
              ? _MonitoringSelection(grant.accountId, project, subject).encode()
              : saved!.value;
      final bound =
          setup
              ? await _commitSelection(
                mode,
                before,
                expectedMode,
                encoded,
                proof(),
                () => confirmSelection(before, expectedMode),
                () => _confirmAction(attempt),
                onSelectionCommitted,
              )
              : before;
      feedbackOwner = (version: bound, state: 'active');
      await confirmSelection(bound, 'active');
      final activity = proof();
      final repository = MergingConnectionRepository(
        connection: source,
        credentialStore: _credentialStore,
        cache: _cache,
        foregroundActivity: activity,
        foregroundCredential: bound,
        fallback: const NoProvidersDashboardRepository(),
        normalizeReport: normalizeGeminiApiPlatformReportJson,
        mapError: (error) => mapReportingError(error, _logger),
        loadCredentialReport: (value, confirmCurrent) async {
          if (value != encoded) throw ConnectionFetchRetired(source.storageKey);
          return _client.fetchReport(
            projectId: project,
            accessToken: accessToken,
            confirmCurrent: () async {
              _confirmAction(attempt);
              await confirmCurrent();
              _confirmAction(attempt);
            },
          );
        },
      );
      snapshot = await repository.loadWithReportSelection(() => updated = true);
    } catch (error) {
      if (error is DashboardLoadException &&
          error.snapshotOrdering.values.any(
            (order) => order.selectionUnverified,
          )) {
        // The credential can still be active after its report fetch retires.
        throw const GeminiMonitoringCancelled();
      }
      if (error is GeminiMonitoringCancelled ||
          error is ForegroundActivityRetired ||
          error is DataModeRetired ||
          error is ConnectionFetchRetired) {
        rethrow;
      }
      await confirmSelection(feedbackOwner.version, feedbackOwner.state);
      _confirmAction(attempt);
      onFailure?.call(
        error is GeminiMonitoringUnavailable
            ? error
            : const GeminiMonitoringUnavailable(),
      );
      rethrow;
    }
    await confirmSelection(feedbackOwner.version, feedbackOwner.state);
    _confirmAction(attempt);
    _cache.retainForegroundReport(snapshot);
    onReport?.call(snapshot, updated: updated);
    return snapshot;
  }

  Future<CredentialVersion> _commitSelection(
    DataModeOperation mode,
    CredentialVersion before,
    String expectedMode,
    String encoded,
    ForegroundActivityProof activity,
    Future<void> Function() confirmSelection,
    VoidCallback confirmAction,
    VoidCallback? onSelectionCommitted,
  ) async {
    CredentialVersion? bound;
    final ran = await mode.guard(() async {
      await confirmSelection();
      final selection = await _access.replaceSelectionIfCurrent(
        encoded,
        before,
        mode: expectedMode,
        activity: ForegroundActivityProof(activity.ticket, () async {
          final current = await activity.isCurrent();
          confirmAction();
          return current;
        }),
      );
      bound = selection?.version;
      if (bound == null) throw ConnectionFetchRetired(source.storageKey);
      // Activation has already retired the old report. Reconcile even if a
      // newer action took ownership while the native reply was in flight.
      _bindingChanges.value++;
      onSelectionCommitted?.call();
    });
    if (!ran) throw DataModeRetired();
    return bound!;
  }
}

final class _MonitoringAttempt {
  _MonitoringAttempt(this.id);

  final String id;
  Future<String?>? openingTicket;
  String? ticket;
}

final class _MonitoringSelection {
  const _MonitoringSelection(this.accountId, this.projectId, this.subject);

  final String accountId;
  final String projectId;
  final String subject;

  String encode() => jsonEncode({
    'accountId': accountId,
    'projectId': projectId,
    'subject': subject,
  });

  static _MonitoringSelection? decode(String value) {
    try {
      if (jsonDecode(value)
          case {
            'accountId': final String accountId,
            'projectId': final String projectId,
            'subject': final String subject,
          }
          when accountId.isNotEmpty &&
              accountId.trim() == accountId &&
              isGeminiProjectId(projectId) &&
              subject.isNotEmpty &&
              subject.trim() == subject) {
        return _MonitoringSelection(accountId, projectId, subject);
      }
    } on FormatException {
      // Keep the stored value out of diagnostics.
    }
    return null;
  }
}
