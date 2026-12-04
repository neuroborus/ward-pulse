import 'package:flutter/services.dart';

import '../providers/connection_lifecycle.dart';
import '../providers/provider_connection.dart';
import '../providers/provider_credential_store.dart';
import '../sync/automatic_poll.dart';
import '../sync/data_mode.dart';
import '../sync/foreground_activity.dart';
import '../sync/provider_sync_logger.dart';
import 'connection_snapshot_cache.dart';
import 'dashboard_load.dart';
import 'dashboard_models.dart';
import 'dashboard_repository.dart';
import 'merging_connection_repository.dart';

/// One source's explicit key check and the cache read used by every other load.
final class ForegroundReportingCheck {
  ForegroundReportingCheck({
    required this.source,
    required SecureProviderCredentialStore credentialStore,
    required ConnectionSnapshotCache cache,
    required ReportNormalizer normalizeReport,
    required CredentialReportLoader loadReport,
    required ProviderSyncLogger logger,
    ForegroundActivity activity = const MethodChannelForegroundActivity(),
  }) : _credentialStore = credentialStore,
       _access = credentialStore.credentialAccess(source)!,
       _cache = cache,
       _normalizeReport = normalizeReport,
       _loadReport = loadReport,
       _logger = logger,
       _activity = activity;

  final ProviderConnectionId source;
  final SecureProviderCredentialStore _credentialStore;
  final ConnectionCredentialStorage _access;
  final ConnectionSnapshotCache _cache;
  final ReportNormalizer _normalizeReport;
  final CredentialReportLoader _loadReport;
  final ProviderSyncLogger _logger;
  final ForegroundActivity _activity;

  DashboardRepository cachedRepository(
    DashboardRepository fallback, {
    required DashboardSnapshotMerger mergeSnapshots,
  }) => MergingConnectionRepository(
    connection: source,
    credentialStore: _credentialStore,
    cache: _cache,
    cacheOnly: true,
    fallback: fallback,
    normalizeReport: _normalizeReport,
    mapError: (error) => mapReportingError(error, _logger),
    logger: _logger,
    mergeSnapshots: mergeSnapshots,
  );

  /// Returns the generation committed by this save, even if a successor wins.
  Future<CredentialVersion> saveKey(String value) =>
      _access.write(value.trim());

  Future<ForegroundActivityProof?> beginActivity() async {
    try {
      final ticket = await _activity.begin();
      return ticket == null
          ? null
          : ForegroundActivityProof(ticket, () => _activity.isCurrent(ticket));
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return null;
    }
  }

  Future<void> endActivity(ForegroundActivityProof proof) async {
    try {
      await _activity.end(proof.ticket);
    } on MissingPluginException {
      // Detaching the Activity retires its ticket.
    } on PlatformException {
      // Android also retires the ticket when the Activity pauses.
    }
  }

  Future<void> check(
    DataModeOperation operation,
    ForegroundActivityProof proof, {
    CredentialVersion? saved,
    required void Function(ConnectionReportingUpdate) onCompleted,
  }) async {
    try {
      if (!operation.allowsLiveWork ||
          AutomaticPollContext.current != null ||
          !await operation.isCurrent()) {
        return;
      }
      await proof.confirm();
      await operation.run(() async {
        final bound = saved ?? (await _access.read())?.version;
        if (bound == null) return;
        await proof.confirm();
        final repository = MergingConnectionRepository(
          connection: source,
          credentialStore: _credentialStore,
          cache: _cache,
          foregroundActivity: proof,
          foregroundCredential: bound,
          fallback: const NoProvidersDashboardRepository(),
          normalizeReport: _normalizeReport,
          loadCredentialReport: _loadReport,
          mapError: (error) => mapReportingError(error, _logger),
          logger: _logger,
        );
        final result = await CapturedDashboardLoad.capture(repository.load);
        final outcome =
            result.reportingOutcomes
                .where((outcome) => outcome.connection == source)
                .firstOrNull;
        if (outcome?.credentialVersion?.sameCache(bound) != true) return;
        final update = ConnectionReportingUpdate.completed(
          outcome!,
          result.snapshotOrdering[source.storageKey],
        );
        await operation.guard(() async {
          if (!await _access.isCurrent(bound) ||
              !await repository.isSnapshotCurrent(
                reportingUpdatesProof([update]),
              )) {
            return;
          }
          await proof.confirm();
          if (result.snapshot case final snapshot?) {
            _cache.retainForegroundReport(snapshot);
          }
          onCompleted(update);
        });
      });
    } on ForegroundActivityRetired {
      // The response can no longer produce a report or feedback.
    } on DataModeRetired {
      // Leaving Live retires transport and publication.
    } on ConnectionFetchRetired {
      // A newer credential or fetch owns this source.
    } on MissingPluginException {
      // Explicit key checks require an Android Activity.
    } on PlatformException {
      // The Providers row independently reports unreadable local storage.
    }
  }
}
