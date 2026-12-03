import 'dart:convert';

import 'package:flutter/widgets.dart';
import 'package:flutter/services.dart';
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

/// One explicit consent request for the account already selected by the user.
final class GeminiMonitoringConsent {
  const GeminiMonitoringConsent({
    required this.accountId,
    required this.projectId,
  });

  final String accountId;
  final String projectId;
  Set<String> get scopes => const {geminiMonitoringScope};
}

/// The authorizer supplies the grant's account from trusted evidence.
final class GeminiMonitoringGrant {
  const GeminiMonitoringGrant({
    required this.request,
    required this.accountId,
    required this.scopes,
    required this.accessToken,
  });

  final GeminiMonitoringConsent request;
  final String accountId;
  final Set<String> scopes;
  final String accessToken;
}

/// Returns null when the user declines. The shipped app has no authorizer.
typedef GeminiMonitoringAuthorizer =
    Future<GeminiMonitoringGrant?> Function(GeminiMonitoringConsent request);

final class GeminiMonitoringAction extends Action<GeminiMonitoringIntent> {
  GeminiMonitoringAction._(this._connection);

  final GeminiMonitoringConnection _connection;

  @override
  Future<DashboardSnapshot> invoke(
    GeminiMonitoringIntent? intent, {
    VoidCallback? onSelectionCommitted,
  }) => _connection._run(intent, onSelectionCommitted);
}

abstract interface class GeminiMonitoringActivity {
  Future<String?> begin();
  Future<bool> isCurrent(String ticket);
  Future<void> end(String ticket);
}

final class MethodChannelGeminiMonitoringActivity
    implements GeminiMonitoringActivity {
  const MethodChannelGeminiMonitoringActivity();

  static const _channel = MethodChannel('app.wardpulse/gemini_monitoring');

  @override
  Future<String?> begin() => _channel.invokeMethod<String>('begin');
  @override
  Future<bool> isCurrent(String ticket) async {
    try {
      return await _channel.invokeMethod<bool>('valid', ticket) == true;
    } on MissingPluginException {
      return false;
    }
  }

  @override
  Future<void> end(String ticket) => _channel.invokeMethod<void>('end', ticket);
}

/// Staged setup and refresh entry points for an explicit foreground action.
/// Normal dashboard repositories use [cachedRepository].
final class GeminiMonitoringConnection {
  GeminiMonitoringConnection({
    required SecureProviderCredentialStore credentialStore,
    required ConnectionSnapshotCache cache,
    required GeminiMonitoringAuthorizer authorize,
    required DataModeAuthority modeAuthority,
    GeminiMonitoringActivity activity =
        const MethodChannelGeminiMonitoringActivity(),
    GeminiMonitoringClient? client,
  }) : _credentialStore = credentialStore,
       _access = credentialStore.credentialAccess(source)!,
       _cache = cache,
       _authorize = authorize,
       _modeAuthority = modeAuthority,
       _activity = activity,
       _client = client ?? GeminiMonitoringClient();

  static const source = ProviderConnectionId.googleGeminiApiPlatform;
  static const _logger = DeveloperProviderSyncLogger();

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
  final DataModeAuthority _modeAuthority;
  final GeminiMonitoringActivity _activity;
  final GeminiMonitoringClient _client;

  /// Only the staged Providers controls dispatch this action.
  late final action = GeminiMonitoringAction._(this);

  Future<DashboardSnapshot> _run(
    GeminiMonitoringIntent? receipt,
    VoidCallback? onSelectionCommitted,
  ) async {
    final intent = receipt?.consume(
      allowTestReceipt: _activity is! MethodChannelGeminiMonitoringActivity,
    );
    if (intent == null ||
        AutomaticPollContext.current != null ||
        DataModeOperation.current != null) {
      throw const GeminiMonitoringUnavailable();
    }
    final account = intent.accountId;
    final setup =
        account == null
            ? null
            : _MonitoringSelection(account, intent.projectId!);
    final ticket = await _activity.begin();
    if (ticket == null) throw const GeminiMonitoringUnavailable();
    final activity = ForegroundActivityProof(
      ticket,
      () => _activity.isCurrent(ticket),
    );
    try {
      final mode = await _modeAuthority.begin();
      if (!mode.allowsLiveWork) throw DataModeRetired();
      return await mode.run(
        () => _read(activity, mode, setup, onSelectionCommitted),
      );
    } on ForegroundActivityRetired {
      throw const GeminiMonitoringUnavailable();
    } finally {
      try {
        await _activity.end(ticket);
      } on MissingPluginException {
        // Activity cleanup already retired the ticket.
      }
    }
  }

  Future<DashboardSnapshot> _read(
    ForegroundActivityProof activity,
    DataModeOperation mode,
    _MonitoringSelection? setup,
    VoidCallback? onSelectionCommitted,
  ) async {
    Future<void> confirmActivity() async {
      if (!await mode.isCurrent()) throw DataModeRetired();
      await activity.confirm();
    }

    await confirmActivity();
    final saved = await _access.read();
    final selection =
        setup ??
        (saved == null ? null : _MonitoringSelection.decode(saved.value));
    if (selection == null) throw const GeminiMonitoringUnavailable();
    final encoded = selection.encode();
    final replace = saved?.value != encoded;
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

    await confirmActivity();
    final request = GeminiMonitoringConsent(
      accountId: selection.accountId,
      projectId: selection.projectId,
    );
    final GeminiMonitoringGrant? grant;
    try {
      grant = await _authorize(request);
    } catch (_) {
      throw const GeminiMonitoringUnavailable();
    }
    await confirmActivity();
    if (grant == null ||
        !identical(grant.request, request) ||
        grant.accountId != selection.accountId ||
        !grant.scopes.contains(geminiMonitoringScope) ||
        !ScopedReportingCredential.isValidValue(grant.accessToken)) {
      throw const GeminiMonitoringUnavailable();
    }
    final accessToken = grant.accessToken;

    final bound =
        replace
            ? await _commitSelection(
              mode,
              before,
              expectedMode,
              encoded,
              activity,
              confirmActivity,
              onSelectionCommitted,
            )
            : before;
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
        if (value != encoded) {
          throw ConnectionFetchRetired(source.storageKey);
        }
        return _client.fetchReport(
          projectId: selection.projectId,
          accessToken: accessToken,
          confirmCurrent: confirmCurrent,
        );
      },
    );
    if (!await _access.isCurrent(bound)) {
      throw ConnectionFetchRetired(source.storageKey);
    }
    final snapshot = await repository.load();
    await confirmActivity();
    _cache.retainForegroundReport(snapshot);
    return snapshot;
  }

  Future<CredentialVersion> _commitSelection(
    DataModeOperation mode,
    CredentialVersion before,
    String expectedMode,
    String encoded,
    ForegroundActivityProof activity,
    Future<void> Function() confirmActivity,
    VoidCallback? onSelectionCommitted,
  ) async {
    CredentialVersion? bound;
    final ran = await mode.guard(() async {
      await confirmActivity();
      final reconnect = await _access.beginReconnectIfCurrent(
        before,
        mode: expectedMode,
        activity: activity,
      );
      if (reconnect == null) throw ConnectionFetchRetired(source.storageKey);
      var committed = false;
      try {
        await confirmActivity();
        committed = await _access.completeReconnect(
          encoded,
          reconnect,
          activity: activity,
        );
      } finally {
        if (!committed) await _access.cancelReconnect(reconnect);
      }
      if (!committed) throw ConnectionFetchRetired(source.storageKey);
      onSelectionCommitted?.call();
      final saved = await _access.read();
      if (saved?.version.generation != reconnect.generation ||
          saved?.value != encoded) {
        throw ConnectionFetchRetired(source.storageKey);
      }
      bound = saved!.version;
    });
    if (!ran) throw DataModeRetired();
    return bound!;
  }
}

final class GeminiMonitoringUnavailable implements Exception {
  const GeminiMonitoringUnavailable();

  @override
  String toString() => 'Gemini API monitoring authorization unavailable.';
}

final class _MonitoringSelection {
  _MonitoringSelection(this.accountId, this.projectId) {
    if (accountId.isEmpty ||
        accountId.trim() != accountId ||
        !_projectId.hasMatch(projectId)) {
      throw const GeminiMonitoringUnavailable();
    }
  }

  static final _projectId = RegExp(r'^[a-z][a-z0-9-]{4,28}[a-z0-9]$');
  final String accountId;
  final String projectId;

  String encode() =>
      jsonEncode({'accountId': accountId, 'projectId': projectId});

  static _MonitoringSelection decode(String value) {
    try {
      if (jsonDecode(value) case {
        'accountId': final String accountId,
        'projectId': final String projectId,
      }) {
        return _MonitoringSelection(accountId, projectId);
      }
    } on FormatException {
      // Discard the stored value from the error.
    }
    throw const GeminiMonitoringUnavailable();
  }
}
