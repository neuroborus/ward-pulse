import 'dart:convert';
import 'dart:ffi' show Abi;

import 'package:ward_pulse_bindings/ward_pulse_bindings.dart';

import '../providers/connection_lifecycle.dart';
import '../providers/provider_connection.dart';
import '../providers/provider_credential_store.dart';
import '../sync/automatic_poll.dart';
import '../sync/data_mode.dart';
import '../sync/foreground_activity.dart';
import '../sync/google_plan_handoff.dart';
import '../sync/provider_reporting.dart';
import '../sync/provider_sync_logger.dart';
import 'connection_snapshot_cache.dart';
import 'dashboard_load.dart';
import 'dashboard_models.dart';
import 'dashboard_repository.dart';
import 'merging_connection_repository.dart';

/// Staged foreground intake for a scope committed by the existing reconnect
/// fence. No production setup or refresh action registers either Plan source.
final class GooglePlanConnection {
  GooglePlanConnection.geminiApps({
    required SecureProviderCredentialStore credentialStore,
    required ConnectionCachePlatform platform,
    required GeminiAppsCapture capture,
    DateTime Function()? clock,
  }) : this._(
         source: ProviderConnectionId.googleGeminiAppsPlan,
         credentialStore: credentialStore,
         platform: platform,
         collect: (request) => readGeminiAppsAllowance(request, capture),
         clock: clock,
       );

  GooglePlanConnection.antigravity({
    required SecureProviderCredentialStore credentialStore,
    required ConnectionCachePlatform platform,
    required AntigravityRunCommand runCommand,
    Abi? abi,
    DateTime Function()? clock,
  }) : this._(
         source: ProviderConnectionId.googleAntigravityPlan,
         credentialStore: credentialStore,
         platform: platform,
         collect:
             (request) => readAntigravityAllowance(
               request,
               runCommand,
               abi: abi ?? Abi.current(),
             ),
         clock: clock,
       );

  GooglePlanConnection._({
    required this.source,
    required SecureProviderCredentialStore credentialStore,
    required ConnectionCachePlatform platform,
    required Future<GooglePlanObservation?> Function(GooglePlanRequest) collect,
    DateTime Function()? clock,
  }) : _store = credentialStore,
       _cache = ConnectionSnapshotCache(
         connection: source.storageKey,
         platform: platform,
         readCredentialVersion: () => credentialStore.readVersion(source),
       ),
       _collect = collect,
       _clock = clock ?? DateTime.now;

  final ProviderConnectionId source;
  final SecureProviderCredentialStore _store;
  final ConnectionSnapshotCache _cache;
  final Future<GooglePlanObservation?> Function(GooglePlanRequest) _collect;
  final DateTime Function() _clock;

  static DashboardLoadException _mapError(Object error) =>
      mapReportingError(error, const DeveloperProviderSyncLogger());

  DashboardRepository cachedRepository({
    required DashboardRepository fallback,
  }) => MergingConnectionRepository(
    connection: source,
    credentialStore: _store,
    cache: _cache,
    cacheOnly: true,
    normalizeReport: normalizeGooglePlanReportJson,
    mapError: _mapError,
    fallback: fallback,
  );

  /// Prototype callers provide the live Activity proof and the owned data mode.
  /// The handoff can publish only under the credential generation it started with.
  Future<DashboardSnapshot> refresh({
    required ForegroundActivityProof activity,
    required DataModeOperation mode,
  }) async {
    if (AutomaticPollContext.current != null ||
        DataModeOperation.current != null ||
        !mode.allowsLiveWork ||
        !await mode.isCurrent()) {
      throw DataModeRetired();
    }
    await activity.confirm();
    final selected = await _store.credentialAccess(source)!.read();
    if (selected == null) throw ConnectionFetchRetired(source.storageKey);

    final repository = MergingConnectionRepository(
      connection: source,
      credentialStore: _store,
      cache: _cache,
      foregroundActivity: activity,
      foregroundCredential: selected.version,
      fallback: const NoProvidersDashboardRepository(),
      normalizeReport: normalizeGooglePlanReportJson,
      mapError: _mapError,
      loadCredentialReport: (accountScope, confirmCurrent) async {
        if (accountScope != selected.value) {
          throw ConnectionFetchRetired(source.storageKey);
        }
        await confirmCurrent();
        // Browser observations have millisecond resolution.
        final requested = _clock().millisecondsSinceEpoch * 1000;
        final request = GooglePlanRequest(source, accountScope);
        final GooglePlanObservation? observation;
        try {
          observation = await _collect(
            request,
          ).timeout(const Duration(seconds: 30));
        } catch (_) {
          throw const ProviderReportingException(
            ProviderReportingFailure.unavailable,
          );
        }
        await confirmCurrent();
        if (observation == null) {
          throw const ProviderReportingException(
            ProviderReportingFailure.unavailable,
          );
        }
        // The repository orders retained reports by native fetch era before
        // comparing timestamps, including after a backward clock correction.
        return jsonEncode({
          'connection': source.storageKey,
          'selectedAccountScope': accountScope,
          'requestedAtMicros': requested,
          'receivedAtMicros': _clock().microsecondsSinceEpoch,
          'observation': observation.toJson(),
        });
      },
    );
    final snapshot = await mode.run(repository.load);
    if (!await mode.isCurrent()) throw DataModeRetired();
    await activity.confirm();
    _cache.retainForegroundReport(snapshot);
    return snapshot;
  }
}
