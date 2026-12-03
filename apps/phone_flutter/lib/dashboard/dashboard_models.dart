import 'dart:convert';

import '../providers/connection_lifecycle.dart';
import '../providers/provider_connection.dart';

enum ReportingOutcomeCategory {
  success,
  authenticationRejected,
  accessDenied,
  transientFailure,
  rateLimited,
  malformedResponse,
  localReadFailure,
}

enum ReportingOutcomeSource { live, cache, mock, local }

enum ReportingOutcomeFreshness { current, stale, unknown }

/// An observation of the ordinary load, never a separate credential probe.
final class ConnectionReportingUpdate {
  const ConnectionReportingUpdate({
    required this.connection,
    this.credentialVersion,
    this.outcome,
    this.attemptEra,
  }) : _failureSelection = null;

  ConnectionReportingUpdate.completed(
    ConnectionReportingOutcome result,
    SnapshotOrdering? ordering,
  ) : connection = result.connection,
      credentialVersion = result.credentialVersion,
      outcome = result,
      attemptEra = ordering?.attemptEra,
      _failureSelection = result.failed ? ordering : null;

  final ProviderConnectionId connection;
  final CredentialVersion? credentialVersion;

  /// Null while the versioned request is actively running.
  final ConnectionReportingOutcome? outcome;

  /// Native ordering evidence for the completed outcome.
  final int? attemptEra;

  // Before a fetch is stamped, failure feedback depends on the cache selection.
  final SnapshotOrdering? _failureSelection;

  bool get checking => outcome == null;
}

/// The display proof for reporting updates with confirmed credential versions.
DashboardSnapshot reportingUpdatesProof(
  Iterable<ConnectionReportingUpdate> updates,
) => DashboardSnapshot.empty()
    .withConnectionVersions(
      {
        for (final update in updates)
          update.connection.storageKey: update.credentialVersion!.values,
      },
      snapshotOrdering: {
        for (final update in updates)
          if (update.attemptEra case final era?)
            update.connection.storageKey: SnapshotOrdering(attemptEra: era)
          else if (update._failureSelection case final selection?)
            update.connection.storageKey: selection,
      },
    )
    .withReportingOutcomes([
      for (final update in updates)
        if (update.outcome case final outcome?) outcome,
    ]);

/// Keeps versioned feedback that can be published together.
Future<void> pruneUnverifiedReportingUpdates(
  Map<ProviderConnectionId, ConnectionReportingUpdate> updates,
  Future<bool> Function(DashboardSnapshot proof) validate,
) async {
  Future<bool> current(Iterable<ConnectionReportingUpdate> candidates) async {
    try {
      return await validate(reportingUpdatesProof(candidates));
    } catch (_) {
      return false;
    }
  }

  // Recheck the survivors together after any individual probes.
  while (updates.isNotEmpty && !await current(updates.values)) {
    final obsolete = <ProviderConnectionId>[];
    for (final entry in updates.entries) {
      if (!await current([entry.value])) obsolete.add(entry.key);
    }
    if (obsolete.isEmpty) {
      // Individual checks cannot replace the complete publication gate.
      if (!await current(updates.values)) updates.clear();
      break;
    }
    for (final id in obsolete) updates.remove(id);
  }
}

/// Phone-only result for an exact connection, independent of account data.
///
/// Contains no secret, response body, or credential-read object. A success only
/// describes current live access when its source, freshness and version agree.
final class ConnectionReportingOutcome {
  const ConnectionReportingOutcome({
    required this.connection,
    required this.category,
    required this.source,
    this.freshness = ReportingOutcomeFreshness.unknown,
    this.credentialVersion,
    this.provisionalReadFailure = false,
  });

  final ProviderConnectionId connection;
  final ReportingOutcomeCategory category;
  final ReportingOutcomeSource source;
  final ReportingOutcomeFreshness freshness;
  final CredentialVersion? credentialVersion;

  /// An unversioned reader error without a managed storage observation.
  final bool provisionalReadFailure;

  bool get failed => category != ReportingOutcomeCategory.success;
  bool get canEditKey =>
      connection.kind == ConnectionKind.platform &&
      (category == ReportingOutcomeCategory.authenticationRejected ||
          category == ReportingOutcomeCategory.accessDenied ||
          category == ReportingOutcomeCategory.localReadFailure);

  String get label => switch (category) {
    ReportingOutcomeCategory.success => 'Connected',
    ReportingOutcomeCategory.authenticationRejected => 'Key rejected',
    ReportingOutcomeCategory.accessDenied => 'Access denied',
    ReportingOutcomeCategory.transientFailure => 'Could not check',
    ReportingOutcomeCategory.rateLimited => 'Rate limited',
    ReportingOutcomeCategory.malformedResponse =>
      'Could not read reporting data',
    ReportingOutcomeCategory.localReadFailure => 'Could not read saved key',
  };

  String get supportingCopy => switch (category) {
    ReportingOutcomeCategory.success => '',
    ReportingOutcomeCategory.authenticationRejected
        when connection == ProviderConnections.anthropicPlatform &&
            source == ReportingOutcomeSource.local =>
      anthropicReportingKeyGuidance,
    ReportingOutcomeCategory.authenticationRejected =>
      'Check the key and try again.',
    ReportingOutcomeCategory.accessDenied =>
      "Check this key's permissions and your account's reporting access.",
    ReportingOutcomeCategory.transientFailure =>
      'Check your connection and try again.',
    ReportingOutcomeCategory.rateLimited =>
      'Try again when the provider allows another request.',
    ReportingOutcomeCategory.malformedResponse =>
      'Try refreshing the reporting data.',
    ReportingOutcomeCategory.localReadFailure =>
      'Edit or remove the saved key to try again.',
  };

  String get connectionLabel {
    for (final entry in providerConnectionCatalog()) {
      if (entry.id == connection) {
        return connection.kind == ConnectionKind.plan
            ? '${providerFamilyLabel(connection.provider)} · ${entry.title}'
            : entry.sourceTitle;
      }
    }
    return '${providerFamilyLabel(connection.provider)} ${connectionKindLabel(connection.kind)}';
  }
}

enum ProviderStatus {
  ok,
  warning,
  error,
  rateLimited,
  authRequired,
  stale,
  unknown,
}

extension ProviderStatusLabel on ProviderStatus {
  String get label {
    return switch (this) {
      ProviderStatus.ok => 'OK',
      ProviderStatus.warning => 'Warning',
      ProviderStatus.error => 'Error',
      ProviderStatus.rateLimited => 'Rate limited',
      ProviderStatus.authRequired => 'Auth required',
      ProviderStatus.stale => 'Stale',
      ProviderStatus.unknown => 'Unknown',
    };
  }
}

enum DashboardSyncIssue {
  noProviders,
  credentialUnavailable,
  authentication,
  permissionDenied,
  rateLimited,
  providerUnavailable,
  invalidResponse,
  codexAuthentication,
  codexPermissionDenied,
  codexUnavailable,
  codexInvalidResponse,
  claudeAuthentication,
  claudePermissionDenied,
  claudeUnavailable,
  claudeInvalidResponse,
  dashboardUnavailable,
}

extension DashboardSyncIssueMessage on DashboardSyncIssue {
  String get message {
    return switch (this) {
      DashboardSyncIssue.noProviders =>
        'Connect a provider on the Providers tab to load dashboard data.',
      DashboardSyncIssue.credentialUnavailable =>
        'The saved key could not be read. Re-enter it on the Providers tab.',
      DashboardSyncIssue.authentication =>
        'The credential was not accepted. Check that you pasted the full key or token.',
      DashboardSyncIssue.permissionDenied =>
        'This credential cannot read the requested usage data. Use a credential with the right permissions.',
      DashboardSyncIssue.rateLimited =>
        'The provider rate limit was reached. Try again shortly.',
      DashboardSyncIssue.providerUnavailable =>
        'Provider reporting is unavailable. Check your connection and try again.',
      DashboardSyncIssue.invalidResponse =>
        'The provider returned an unsupported reporting response.',
      DashboardSyncIssue.codexAuthentication =>
        'Codex sign-in expired. Reconnect your Codex plan on the Providers tab.',
      DashboardSyncIssue.codexPermissionDenied =>
        'This Codex plan connection cannot access usage reporting.',
      DashboardSyncIssue.codexUnavailable =>
        'Codex usage is unavailable. Check your connection and try again.',
      DashboardSyncIssue.codexInvalidResponse =>
        'Codex returned an unsupported usage response.',
      DashboardSyncIssue.claudeAuthentication =>
        'Claude sign-in expired. Reconnect your Claude plan on the Providers tab.',
      DashboardSyncIssue.claudePermissionDenied =>
        'This Claude plan connection cannot access usage reporting.',
      DashboardSyncIssue.claudeUnavailable =>
        'Claude usage is unavailable. Check your connection and try again.',
      DashboardSyncIssue.claudeInvalidResponse =>
        'Claude returned an unsupported usage response.',
      DashboardSyncIssue.dashboardUnavailable =>
        'Dashboard data could not be loaded.',
    };
  }
}

typedef SnapshotPayloadOrder = ({int era, int generatedAtMicros});
typedef SnapshotCacheObservation = ({String order, String? rowId});

/// Phone-only evidence tied to one connection's cache epoch.
final class SnapshotOrdering {
  const SnapshotOrdering({
    this.payload,
    this.confirmedRowId,
    this.cacheObservation,
    this.attemptEra,
    this.emptyCacheOrder,
    this.selectionUnverified = false,
  });

  final SnapshotPayloadOrder? payload;

  /// Write identity from the paired native read, when the payload is durable.
  final String? confirmedRowId;

  /// Paired native observation against which a RAM payload was selected.
  final SnapshotCacheObservation? cacheObservation;
  final int? attemptEra;

  /// Native order of the observed payload (or its absence) and clock floor.
  /// This also qualifies a retained payload when failure precedes admission.
  final String? emptyCacheOrder;

  /// A failed selection without enough evidence to qualify publication.
  final bool selectionUnverified;
}

class DashboardSnapshot {
  DashboardSnapshot({
    required this.generatedAt,
    required this.overallStatus,
    required this.accounts,
    required this.todayTotal,
    required this.weekTotal,
    required this.monthTotal,
    required this.alerts,
    required this.watchSummary,
    this.alertConditions = const [],
    this.syncIssue,
    this.syncDetails,
    this.syncRejection,
    Map<String, Map<String, String>> connectionVersions = const {},
    Map<String, SnapshotOrdering> snapshotOrdering = const {},
    Iterable<ConnectionReportingOutcome> reportingOutcomes = const [],
  }) : connectionVersions = Map.unmodifiable({
         for (final entry in connectionVersions.entries)
           entry.key: Map<String, String>.unmodifiable(entry.value),
       }),
       snapshotOrdering = Map.unmodifiable(snapshotOrdering),
       reportingOutcomes = List.unmodifiable(reportingOutcomes);

  final DateTime generatedAt;
  final ProviderStatus overallStatus;
  final List<ProviderSnapshot> accounts;
  final BudgetState todayTotal;
  final BudgetState weekTotal;
  final BudgetState monthTotal;
  final List<AlertSummary> alerts;
  final List<AlertCondition> alertConditions;
  final WatchSummary watchSummary;
  final DashboardSyncIssue? syncIssue;
  final String? syncDetails;
  final ConnectionRejection? syncRejection;

  /// Phone-only lifecycle evidence for reads, selected data and attempts.
  final Map<String, Map<String, String>> connectionVersions;

  /// Phone-only ordering evidence for connection selections and attempts.
  final Map<String, SnapshotOrdering> snapshotOrdering;

  /// Phone-only reporting results, including failures with no account data.
  final List<ConnectionReportingOutcome> reportingOutcomes;

  String? get syncTooltip {
    final issue = syncIssue;
    if (issue == null) {
      return null;
    }

    final details = syncDetails;
    return details == null ? issue.message : '${issue.message}\n$details';
  }

  /// Idle live dashboard with no connected accounts (clears Wear rings/credits).
  ///
  /// Not a sync failure: [accounts] empty is the signal. [overallStatus] stays
  /// [ProviderStatus.ok] so Glance does not show a false fault chrome.
  factory DashboardSnapshot.empty({DateTime? generatedAt}) {
    return DashboardSnapshot(
      generatedAt: (generatedAt ?? DateTime.now()).toUtc(),
      overallStatus: ProviderStatus.ok,
      accounts: const [],
      todayTotal: const BudgetState.unknownPeriod('today'),
      weekTotal: const BudgetState.unknownPeriod('week'),
      monthTotal: const BudgetState.unknownPeriod('month'),
      alerts: const [],
      watchSummary: const WatchSummary(
        todayUsedPercent: null,
        weekUsedPercent: null,
        status: ProviderStatus.ok,
      ),
    );
  }

  factory DashboardSnapshot.fromJsonString(String source) {
    return DashboardSnapshot.fromJson(_jsonMap(jsonDecode(source)));
  }

  factory DashboardSnapshot.fromJson(Map<String, dynamic> json) {
    return DashboardSnapshot(
      generatedAt: DateTime.parse(json['generatedAt'] as String),
      overallStatus: _statusFromJson(json['overallStatus']),
      accounts: _jsonList(json['accounts'], ProviderSnapshot.fromJson),
      todayTotal: BudgetState.fromJson(_jsonMap(json['todayTotal'])),
      weekTotal: BudgetState.fromJson(_jsonMap(json['weekTotal'])),
      monthTotal: BudgetState.fromJson(_jsonMap(json['monthTotal'])),
      alerts: _jsonList(json['alerts'], AlertSummary.fromJson),
      alertConditions:
          json['alertConditions'] == null
              ? const []
              : _jsonList(json['alertConditions'], AlertCondition.fromJson),
      watchSummary: WatchSummary.fromJson(_jsonMap(json['watchSummary'])),
    );
  }

  String toJsonString() => jsonEncode(toJson());

  Map<String, dynamic> toJson() => {
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'overallStatus': overallStatus.name,
    'accounts': accounts.map((account) => account.toJson()).toList(),
    'todayTotal': todayTotal.toJson(),
    'weekTotal': weekTotal.toJson(),
    'monthTotal': monthTotal.toJson(),
    'alerts': alerts.map((alert) => alert.toJson()).toList(),
    if (alertConditions.isNotEmpty)
      'alertConditions':
          alertConditions.map((condition) => condition.toJson()).toList(),
    'watchSummary': watchSummary.toJson(),
  };

  ProviderSnapshot? get primaryAccount {
    return accounts.isEmpty ? null : accounts.first;
  }

  DashboardSnapshot withStaleStatus({
    DashboardSyncIssue? syncIssue,
    String? syncDetails,
    ConnectionRejection? syncRejection,
  }) {
    return DashboardSnapshot(
      generatedAt: generatedAt,
      overallStatus: ProviderStatus.stale,
      accounts: accounts
          .map((account) => account._withStatus(ProviderStatus.stale))
          .toList(growable: false),
      todayTotal: todayTotal,
      weekTotal: weekTotal,
      monthTotal: monthTotal,
      alerts: alerts,
      alertConditions: alertConditions,
      watchSummary: watchSummary._withStatus(ProviderStatus.stale),
      syncIssue: syncIssue,
      syncDetails: syncDetails,
      syncRejection: syncRejection,
      connectionVersions: connectionVersions,
      snapshotOrdering: snapshotOrdering,
      reportingOutcomes: reportingOutcomes,
    );
  }

  DashboardSnapshot withSyncIssue(
    DashboardSyncIssue issue, {
    String? details,
    ConnectionRejection? rejection,
  }) {
    return DashboardSnapshot(
      generatedAt: generatedAt,
      overallStatus: overallStatus,
      accounts: accounts,
      todayTotal: todayTotal,
      weekTotal: weekTotal,
      monthTotal: monthTotal,
      alerts: alerts,
      alertConditions: alertConditions,
      watchSummary: watchSummary,
      syncIssue: issue,
      syncDetails: details,
      syncRejection: rejection,
      connectionVersions: connectionVersions,
      snapshotOrdering: snapshotOrdering,
      reportingOutcomes: reportingOutcomes,
    );
  }

  DashboardSnapshot withConnectionVersions(
    Map<String, Map<String, String>> versions, {
    Map<String, SnapshotOrdering>? snapshotOrdering,
  }) => DashboardSnapshot(
    generatedAt: generatedAt,
    overallStatus: overallStatus,
    accounts: accounts,
    todayTotal: todayTotal,
    weekTotal: weekTotal,
    monthTotal: monthTotal,
    alerts: alerts,
    alertConditions: alertConditions,
    watchSummary: watchSummary,
    syncIssue: syncIssue,
    syncDetails: syncDetails,
    syncRejection: syncRejection,
    connectionVersions: versions,
    snapshotOrdering: snapshotOrdering ?? this.snapshotOrdering,
    reportingOutcomes: reportingOutcomes,
  );

  DashboardSnapshot withAccounts(List<ProviderSnapshot> values) =>
      DashboardSnapshot(
        generatedAt: generatedAt,
        overallStatus: overallStatus,
        accounts: values,
        todayTotal: todayTotal,
        weekTotal: weekTotal,
        monthTotal: monthTotal,
        alerts: alerts,
        alertConditions: alertConditions,
        watchSummary: watchSummary,
        syncIssue: syncIssue,
        syncDetails: syncDetails,
        syncRejection: syncRejection,
        connectionVersions: connectionVersions,
        snapshotOrdering: snapshotOrdering,
        reportingOutcomes: reportingOutcomes,
      );

  DashboardSnapshot withReportingOutcomes(
    Iterable<ConnectionReportingOutcome> outcomes,
  ) => DashboardSnapshot(
    generatedAt: generatedAt,
    overallStatus: overallStatus,
    accounts: accounts,
    todayTotal: todayTotal,
    weekTotal: weekTotal,
    monthTotal: monthTotal,
    alerts: alerts,
    alertConditions: alertConditions,
    watchSummary: watchSummary,
    syncIssue: syncIssue,
    syncDetails: syncDetails,
    syncRejection: syncRejection,
    connectionVersions: connectionVersions,
    snapshotOrdering: snapshotOrdering,
    reportingOutcomes: outcomes,
  );
}

/// Private history scope from an accepted credential's lifecycle identity digest.
/// Currentness stamps and normalized account IDs remain separate.
final class HistoryOwner {
  const HistoryOwner({required this.connection, required this.identity});

  final String connection;
  final String identity;

  /// Only successfully committed, captured credentials can own history.
  static HistoryOwner? fromVersion(
    String connection,
    CredentialVersion version,
  ) {
    final identity = version.values['identity'];
    final committed = version.values['committedConnection'];
    if (identity == null ||
        identity.isEmpty ||
        committed == null ||
        committed.isEmpty)
      return null;
    return HistoryOwner(connection: connection, identity: identity);
  }

  factory HistoryOwner.fromJson(Map<String, dynamic> json) => HistoryOwner(
    connection: json['connection'] as String,
    identity: json['identity'] as String,
  );

  Map<String, dynamic> toJson() => {
    'connection': connection,
    'identity': identity,
  };

  @override
  bool operator ==(Object other) =>
      other is HistoryOwner &&
      other.connection == connection &&
      other.identity == identity;

  @override
  int get hashCode => Object.hash(connection, identity);
}

/// The report's UTC interval. A day within it can still have unknown readings.
class UsageCoverage {
  const UsageCoverage({required this.startAt, required this.endExclusive});

  final DateTime startAt;
  final DateTime endExclusive;

  Iterable<DateTime> get utcDays sync* {
    for (
      var day = startAt.toUtc();
      day.isBefore(endExclusive);
      day = day.add(const Duration(days: 1))
    ) {
      yield day;
    }
  }

  factory UsageCoverage.fromJson(Map<String, dynamic> json) {
    final startAt = DateTime.parse(json['startAt'] as String).toUtc();
    final endExclusive = DateTime.parse(json['endExclusive'] as String).toUtc();
    if (!startAt.isBefore(endExclusive)) {
      throw const FormatException('Invalid usage coverage interval.');
    }
    return UsageCoverage(startAt: startAt, endExclusive: endExclusive);
  }

  Map<String, dynamic> toJson() => {
    'startAt': startAt.toUtc().toIso8601String(),
    'endExclusive': endExclusive.toUtc().toIso8601String(),
  };
}

class ProviderSnapshot {
  const ProviderSnapshot({
    required this.accountId,
    required this.provider,
    this.connection,
    this.historyOwner,
    required this.status,
    required this.today,
    required this.week,
    required this.month,
    this.budgetCoverageEndExclusive,
    this.usageCoverage,
    this.apiFundsAvailable,
    required this.credits,
    required this.allowances,
    required this.buckets,
    required this.modelBreakdown,
    required this.lastSuccessfulSyncAt,
    this.lastError,
  });

  final String accountId;
  final String provider;

  /// Connection storage key stamped by the Rust adapter, when present.
  ///
  /// Carried verbatim so the round trip back into the core keeps alert rules
  /// keyed by connection rather than by provider family.
  final String? connection;
  final HistoryOwner? historyOwner;
  final ProviderStatus status;
  final BudgetState today;
  final BudgetState week;
  final BudgetState month;

  /// Exclusive UTC end of reported spend for a source that counts only
  /// completed days; null when spend includes the current day.
  final DateTime? budgetCoverageEndExclusive;
  final UsageCoverage? usageCoverage;
  final bool? apiFundsAvailable;
  final List<CreditState> credits;
  final List<AllowanceState> allowances;
  final List<UsageBucket> buckets;
  final List<ModelUsage> modelBreakdown;
  final DateTime? lastSuccessfulSyncAt;
  final ProviderErrorSummary? lastError;

  factory ProviderSnapshot.fromJson(Map<String, dynamic> json) {
    return ProviderSnapshot(
      accountId: json['accountId'] as String,
      provider: json['provider'] as String,
      connection: json['connection'] as String?,
      historyOwner:
          json['historyOwner'] == null
              ? null
              : HistoryOwner.fromJson(_jsonMap(json['historyOwner'])),
      status: _statusFromJson(json['status']),
      today: BudgetState.fromJson(_jsonMap(json['today'])),
      week: BudgetState.fromJson(_jsonMap(json['week'])),
      month: BudgetState.fromJson(_jsonMap(json['month'])),
      budgetCoverageEndExclusive: _optionalDateTime(
        json['budgetCoverageEndExclusive'],
      ),
      usageCoverage:
          json['usageCoverage'] == null
              ? null
              : UsageCoverage.fromJson(_jsonMap(json['usageCoverage'])),
      apiFundsAvailable: json['apiFundsAvailable'] as bool?,
      credits: _jsonList(json['credits'], CreditState.fromJson),
      allowances:
          json['allowances'] == null
              ? const <AllowanceState>[]
              : _jsonList(json['allowances'], AllowanceState.fromJson),
      buckets: _jsonList(json['buckets'], UsageBucket.fromJson),
      modelBreakdown: _jsonList(json['modelBreakdown'], ModelUsage.fromJson),
      lastSuccessfulSyncAt: _optionalDateTime(json['lastSuccessfulSyncAt']),
      lastError:
          json['lastError'] == null
              ? null
              : ProviderErrorSummary.fromJson(_jsonMap(json['lastError'])),
    );
  }

  Map<String, dynamic> toJson() => {
    'accountId': accountId,
    'provider': provider,
    if (connection != null) 'connection': connection,
    if (historyOwner != null) 'historyOwner': historyOwner!.toJson(),
    'status': status.name,
    'today': today.toJson(),
    'week': week.toJson(),
    'month': month.toJson(),
    if (budgetCoverageEndExclusive != null)
      'budgetCoverageEndExclusive':
          budgetCoverageEndExclusive!.toUtc().toIso8601String(),
    if (usageCoverage != null) 'usageCoverage': usageCoverage!.toJson(),
    if (apiFundsAvailable != null) 'apiFundsAvailable': apiFundsAvailable,
    'credits': credits.map((credit) => credit.toJson()).toList(),
    'allowances': allowances.map((allowance) => allowance.toJson()).toList(),
    'buckets': buckets.map((bucket) => bucket.toJson()).toList(),
    'modelBreakdown': modelBreakdown.map((model) => model.toJson()).toList(),
    'lastSuccessfulSyncAt': lastSuccessfulSyncAt?.toUtc().toIso8601String(),
    'lastError': lastError?.toJson(),
  };

  String get providerLabel => providerDisplayLabel(provider);

  ProviderConnectionId? get source =>
      ProviderConnectionId.fromSnapshot(provider, connection);

  /// Native ownership requires an explicit, matching source key.
  String? get lifecycleConnection =>
      connection == null ? null : source?.storageKey;

  /// New sources need a source-bound history owner to observe plan recovery.
  bool get hasRecoveryIdentity {
    if (ProviderConnectionId.usesLegacyIdentity(provider)) {
      return ProviderConnectionId.alertKey(provider, connection) != null;
    }
    final key = lifecycleConnection;
    final owner = historyOwner;
    return key != null &&
        owner != null &&
        owner.connection == key &&
        owner.identity.trim().isNotEmpty;
  }

  ProviderSnapshot _withStatus(ProviderStatus value) {
    return ProviderSnapshot(
      accountId: accountId,
      provider: provider,
      connection: connection,
      historyOwner: historyOwner,
      status: value,
      today: today,
      week: week,
      month: month,
      budgetCoverageEndExclusive: budgetCoverageEndExclusive,
      usageCoverage: usageCoverage,
      apiFundsAvailable: apiFundsAvailable,
      credits: credits,
      allowances: allowances,
      buckets: buckets,
      modelBreakdown: modelBreakdown,
      lastSuccessfulSyncAt: lastSuccessfulSyncAt,
      lastError: lastError,
    );
  }
}

class ProviderErrorSummary {
  const ProviderErrorSummary({required this.code, required this.message});

  final String code;
  final String message;

  factory ProviderErrorSummary.fromJson(Map<String, dynamic> json) {
    return ProviderErrorSummary(
      code: json['code'] as String,
      message: json['message'] as String,
    );
  }

  Map<String, dynamic> toJson() => {'code': code, 'message': message};
}

class UsageBucket {
  const UsageBucket({
    required this.startAt,
    required this.endAt,
    required this.cost,
    required this.inputTokens,
    required this.outputTokens,
    required this.cachedTokens,
    this.reportedTotalTokens,
    this.tokenTotalUnavailable = false,
    required this.requests,
    required this.model,
    this.project,
    this.user,
  });

  final DateTime startAt;
  final DateTime endAt;
  final Money? cost;
  final int? inputTokens;
  final int? outputTokens;
  final int? cachedTokens;
  final int? reportedTotalTokens;
  final bool tokenTotalUnavailable;
  final int? requests;
  final String? model;
  final String? project;
  final String? user;

  factory UsageBucket.fromJson(Map<String, dynamic> json) {
    return UsageBucket(
      startAt: DateTime.parse(json['startAt'] as String),
      endAt: DateTime.parse(json['endAt'] as String),
      cost: Money.maybeFromJson(json['cost']),
      inputTokens: (json['inputTokens'] as num?)?.toInt(),
      outputTokens: (json['outputTokens'] as num?)?.toInt(),
      cachedTokens: (json['cachedTokens'] as num?)?.toInt(),
      reportedTotalTokens: (json['totalTokens'] as num?)?.toInt(),
      tokenTotalUnavailable: json['tokenTotalUnavailable'] as bool? ?? false,
      requests: (json['requests'] as num?)?.toInt(),
      model: json['model'] as String?,
      project: json['project'] as String?,
      user: json['user'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
    'startAt': startAt.toUtc().toIso8601String(),
    'endAt': endAt.toUtc().toIso8601String(),
    'cost': cost?.toJson(),
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'cachedTokens': cachedTokens,
    'totalTokens': reportedTotalTokens,
    if (tokenTotalUnavailable) 'tokenTotalUnavailable': true,
    'requests': requests,
    'model': model,
    'project': project,
    'user': user,
  };

  int? get totalTokens {
    if (reportedTotalTokens != null) {
      return reportedTotalTokens;
    }

    if (tokenTotalUnavailable ||
        (inputTokens == null && outputTokens == null)) {
      return null;
    }

    return (inputTokens ?? 0) + (outputTokens ?? 0);
  }
}

enum AllowanceSource { plan, purchased }

/// Necessary included Plan constraints, scoped to the allowance's account and owner.
class RecoveryRequirements {
  const RecoveryRequirements({
    required this.allowanceIds,
    required this.complete,
  });

  final List<String> allowanceIds;
  final bool complete;

  static RecoveryRequirements? maybeFromJson(Object? value) {
    if (value is! Map<String, dynamic> ||
        value.keys.any((key) => key != 'allowanceIds' && key != 'complete') ||
        value['complete'] is! bool ||
        value['allowanceIds'] is! List)
      return null;
    final ids = value['allowanceIds'] as List;
    if (ids.isEmpty ||
        ids.any((id) => id is! String || id.isEmpty) ||
        ids.toSet().length != ids.length)
      return null;
    return RecoveryRequirements(
      allowanceIds: ids.cast<String>(),
      complete: value['complete'] as bool,
    );
  }

  Map<String, dynamic> toJson() => {
    'allowanceIds': allowanceIds,
    'complete': complete,
  };
}

class AllowanceState {
  const AllowanceState({
    this.recoveryRequirements,
    required this.id,
    required this.source,
    required this.label,
    required this.usedPercent,
    required this.used,
    required this.limit,
    required this.remaining,
    this.unlimited = false,
    required this.windowMinutes,
    required this.resetsAt,
    required this.status,
  });

  final RecoveryRequirements? recoveryRequirements;
  final String id;
  final AllowanceSource source;
  final String label;
  final double? usedPercent;
  final Quantity? used;
  final Quantity? limit;
  final Quantity? remaining;
  final bool unlimited;
  final int? windowMinutes;
  final DateTime? resetsAt;
  final ProviderStatus status;

  factory AllowanceState.fromJson(Map<String, dynamic> json) {
    return AllowanceState(
      recoveryRequirements: RecoveryRequirements.maybeFromJson(
        json['recoveryRequirements'],
      ),
      id: json['id'] as String,
      source: switch (json['source']) {
        'purchased' => AllowanceSource.purchased,
        _ => AllowanceSource.plan,
      },
      label: json['label'] as String,
      usedPercent: (json['usedPercent'] as num?)?.toDouble(),
      used: Quantity.maybeFromJson(json['used']),
      limit: Quantity.maybeFromJson(json['limit']),
      remaining: Quantity.maybeFromJson(json['remaining']),
      unlimited: json['unlimited'] == true,
      windowMinutes: (json['windowMinutes'] as num?)?.toInt(),
      resetsAt: _optionalDateTime(json['resetsAt']),
      status: _statusFromJson(json['status']),
    );
  }

  Map<String, dynamic> toJson() => {
    'id': id,
    'source': source.name,
    if (recoveryRequirements != null)
      'recoveryRequirements': recoveryRequirements!.toJson(),
    'label': label,
    'usedPercent': usedPercent,
    'used': used?.toJson(),
    'limit': limit?.toJson(),
    'remaining': remaining?.toJson(),
    'unlimited': unlimited,
    'windowMinutes': windowMinutes,
    'resetsAt': resetsAt?.toUtc().toIso8601String(),
    'status': status.name,
  };

  double? get usedFraction {
    final value = usedPercent;
    return value == null ? null : (value / 100).clamp(0.0, 1.0).toDouble();
  }

  /// Remaining capacity as a 0–1 fraction (matches Wear/WFF remaining arcs).
  double? get remainingFraction {
    final used = usedFraction;
    return used == null ? null : (1.0 - used).clamp(0.0, 1.0).toDouble();
  }

  String get usedPercentLabel {
    final value = usedPercent;
    if (value == null) {
      return 'Unknown';
    }

    final places = value.truncateToDouble() == value ? 0 : 1;
    return '${value.toStringAsFixed(places)}%';
  }

  String get remainingPercentLabel {
    final value = usedPercent;
    if (value == null) {
      return 'Unknown';
    }

    final remaining = (100.0 - value).clamp(0.0, 100.0);
    final places = remaining.truncateToDouble() == remaining ? 0 : 1;
    return '${remaining.toStringAsFixed(places)}%';
  }
}

class Quantity {
  const Quantity({required this.value, required this.unit});

  final String value;
  final String unit;

  factory Quantity.fromJson(Map<String, dynamic> json) {
    return Quantity(
      value: json['value'] as String,
      unit: json['unit'] as String,
    );
  }

  static Quantity? maybeFromJson(Object? value) {
    return value == null ? null : Quantity.fromJson(_jsonMap(value));
  }

  Map<String, dynamic> toJson() => {'value': value, 'unit': unit};

  /// The one display form of a reported quantity
  /// (`PHONE_DASHBOARD_DESIGN.md`, Balances).
  String get label => '${formatQuantityValue(value)} $unit';
}

/// A balance in full, grouped, to at most one decimal place:
/// `500.0000000000` → `500`, `12.50` → `12.5`, `62479.294375` → `62,479.3`.
///
/// Everything past the first decimal is the provider's own arithmetic and
/// nobody acts on it. The Dashboard does not compact — that is what a glance
/// does, and this is the screen the figure is read on — so the digits that
/// survive are grouped, the way this screen has always written a long count
/// (`PHONE_DASHBOARD_DESIGN.md`, Balances).
///
/// A whole number keeps every digit it arrived with: grouping is applied to the
/// text, never to a parsed number, so a balance longer than a double can hold
/// is separated but never reshaped. Text that is not a number keeps itself,
/// ungrouped — inventing a rounding, or a separator, for something unparsed
/// would say more than the payload does.
String formatQuantityValue(String value) {
  if (!value.contains('.')) {
    return _wholeNumber.hasMatch(value) ? _groupDigits(value) : value;
  }
  final parsed = double.tryParse(value);
  if (parsed == null) {
    return value;
  }
  final rounded = (parsed * 10).round() / 10;
  final places = rounded.truncateToDouble() == rounded ? 0 : 1;
  return _groupDigits(rounded.toStringAsFixed(places));
}

final RegExp _wholeNumber = RegExp(r'^-?\d+$');

/// Separates the integer part every third digit: `19213690951` →
/// `19,213,690,951`, `-1234.5` → `-1,234.5`.
///
/// The one grouping in the app, shared by [formatQuantityValue] and
/// [formatCount], so a balance and a count beside it on the same screen cannot
/// disagree about how a long number is written. It works on the text: the sign
/// and everything from the decimal point on are carried through untouched, and
/// no digit is parsed, so precision a double could not hold survives.
String _groupDigits(String value) {
  final negative = value.startsWith('-');
  final body = negative ? value.substring(1) : value;
  final point = body.indexOf('.');
  final whole = point == -1 ? body : body.substring(0, point);
  final fraction = point == -1 ? '' : body.substring(point);

  final buffer = StringBuffer();
  if (negative) {
    buffer.write('-');
  }
  for (var index = 0; index < whole.length; index += 1) {
    final remaining = whole.length - index;
    buffer.write(whole[index]);

    if (remaining > 1 && remaining % 3 == 1) {
      buffer.write(',');
    }
  }
  buffer.write(fraction);

  return buffer.toString();
}

class BudgetState {
  const BudgetState({
    required this.period,
    required this.spent,
    required this.limit,
    required this.remaining,
    required this.usedPercent,
    required this.projectedTotal,
    required this.status,
  });

  /// Empty period card when no platform spend connection is present.
  const BudgetState.unknownPeriod(this.period)
    : spent = null,
      limit = null,
      remaining = null,
      usedPercent = null,
      projectedTotal = null,
      status = ProviderStatus.unknown;

  final String period;
  final Money? spent;
  final Money? limit;
  final Money? remaining;
  final double? usedPercent;
  final Money? projectedTotal;
  final ProviderStatus status;

  factory BudgetState.fromJson(Map<String, dynamic> json) {
    return BudgetState(
      period: json['period'] as String,
      spent: Money.maybeFromJson(json['spent']),
      limit: Money.maybeFromJson(json['limit']),
      remaining: Money.maybeFromJson(json['remaining']),
      usedPercent: (json['usedPercent'] as num?)?.toDouble(),
      projectedTotal: Money.maybeFromJson(json['projectedTotal']),
      status: _statusFromJson(json['status']),
    );
  }

  Map<String, dynamic> toJson() => {
    'period': period,
    'spent': spent?.toJson(),
    'limit': limit?.toJson(),
    'remaining': remaining?.toJson(),
    'usedPercent': usedPercent,
    'projectedTotal': projectedTotal?.toJson(),
    'status': status.name,
  };

  String get periodLabel {
    return switch (period) {
      'today' => 'Today',
      'week' => 'Week',
      'month' => 'Month',
      _ => period,
    };
  }
}

class Money {
  const Money({required this.minorUnits, required this.currency});

  final int minorUnits;
  final String currency;

  factory Money.fromJson(Map<String, dynamic> json) {
    return Money(
      minorUnits: (json['minorUnits'] as num).toInt(),
      currency: json['currency'] as String,
    );
  }

  static Money? maybeFromJson(Object? value) {
    if (value == null) {
      return null;
    }

    return Money.fromJson(_jsonMap(value));
  }

  Map<String, dynamic> toJson() => {
    'minorUnits': minorUnits,
    'currency': currency,
  };

  String get _sign => minorUnits < 0 ? '-' : '';

  String get _absoluteAmount {
    final major = (minorUnits ~/ 100).abs();
    final minor = minorUnits.remainder(100).abs().toString().padLeft(2, '0');
    return '$major.$minor';
  }

  String get label => '$_sign$currency $_absoluteAmount';
}

class CreditState {
  const CreditState({
    required this.remaining,
    required this.granted,
    required this.expiresAt,
    required this.source,
  }) : walletCurrency = null,
       remainingExact = null;

  const CreditState._({
    required this.remaining,
    required this.granted,
    required this.expiresAt,
    required this.source,
    this.walletCurrency,
    this.remainingExact,
  });

  static final _subMinorAmount = RegExp(
    r'^-?[0-9]+\.[0-9]{2}[0-9]*[1-9][0-9]*(?![\s\S])',
  );

  final Money? remaining;
  final String? remainingExact;
  final String? walletCurrency;
  final Money? granted;
  final DateTime? expiresAt;
  final String source;

  factory CreditState.fromJson(Map<String, dynamic> json) {
    final walletCurrency = json['walletCurrency'] as String?;
    final exact = json['remainingExact'] as String?;
    final remaining = json['remaining'];
    if (walletCurrency != null &&
        (!const {'USD', 'CNY'}.contains(walletCurrency) ||
            (remaining != null &&
                (remaining is! Map ||
                    remaining['currency'] != walletCurrency ||
                    remaining['minorUnits'] is! int)))) {
      throw const FormatException('Invalid wallet balance.');
    }
    if (exact != null &&
        (walletCurrency == null ||
            remaining != null ||
            !_subMinorAmount.hasMatch(exact))) {
      throw const FormatException('Invalid exact wallet balance.');
    }
    return CreditState._(
      remaining: Money.maybeFromJson(remaining),
      remainingExact: exact,
      walletCurrency: walletCurrency,
      granted: Money.maybeFromJson(json['granted']),
      expiresAt: _optionalDateTime(json['expiresAt']),
      source: json['source'] as String,
    );
  }

  Map<String, dynamic> toJson() => {
    'remaining': remaining?.toJson(),
    if (remainingExact != null) 'remainingExact': remainingExact,
    if (walletCurrency != null) 'walletCurrency': walletCurrency,
    'granted': granted?.toJson(),
    'expiresAt': expiresAt?.toUtc().toIso8601String(),
    'source': source,
  };

  String? get walletBalanceLabel {
    final currency = walletCurrency;
    if (currency == null) return null;
    final money = remaining;
    final amount =
        remainingExact ??
        (money == null ? null : '${money._sign}${money._absoluteAmount}');
    return amount == null
        ? '$currency · Balance unavailable'
        : '$currency ${_groupDigits(amount)}';
  }
}

class ModelUsage {
  const ModelUsage({
    required this.model,
    required this.cost,
    required this.inputTokens,
    required this.outputTokens,
    required this.requests,
  });

  final String model;
  final Money? cost;
  final int? inputTokens;
  final int? outputTokens;
  final int? requests;

  factory ModelUsage.fromJson(Map<String, dynamic> json) {
    return ModelUsage(
      model: json['model'] as String,
      cost: Money.maybeFromJson(json['cost']),
      inputTokens: (json['inputTokens'] as num?)?.toInt(),
      outputTokens: (json['outputTokens'] as num?)?.toInt(),
      requests: (json['requests'] as num?)?.toInt(),
    );
  }

  Map<String, dynamic> toJson() => {
    'model': model,
    'cost': cost?.toJson(),
    'inputTokens': inputTokens,
    'outputTokens': outputTokens,
    'requests': requests,
  };

  int? get totalTokens {
    if (inputTokens == null && outputTokens == null) {
      return null;
    }

    return (inputTokens ?? 0) + (outputTokens ?? 0);
  }
}

class AlertSummary {
  const AlertSummary({required this.severity, required this.message});

  final String severity;
  final String message;

  factory AlertSummary.fromJson(Map<String, dynamic> json) {
    return AlertSummary(
      severity: json['severity'] as String,
      message: json['message'] as String,
    );
  }

  Map<String, dynamic> toJson() => {'severity': severity, 'message': message};
}

enum AlertBudgetPeriod { today, week, month }

sealed class AlertConditionTarget {
  const AlertConditionTarget();

  factory AlertConditionTarget.fromJson(Map<String, dynamic> json) {
    return switch (json['kind']) {
      'allowance' => AllowanceAlertTarget(
        source: AllowanceSource.values.byName(json['source'] as String),
        id: json['id'] as String,
      ),
      'budget' => BudgetAlertTarget(
        period: AlertBudgetPeriod.values.byName(json['period'] as String),
      ),
      _ => throw const FormatException('Unknown alert condition target.'),
    };
  }

  Map<String, dynamic> toJson();
}

final class AllowanceAlertTarget extends AlertConditionTarget {
  const AllowanceAlertTarget({required this.source, required this.id});

  final AllowanceSource source;
  final String id;

  @override
  Map<String, dynamic> toJson() => {
    'kind': 'allowance',
    'source': source.name,
    'id': id,
  };

  @override
  bool operator ==(Object other) =>
      other is AllowanceAlertTarget && other.source == source && other.id == id;

  @override
  int get hashCode => Object.hash(source, id);
}

final class BudgetAlertTarget extends AlertConditionTarget {
  const BudgetAlertTarget({required this.period});

  final AlertBudgetPeriod period;

  @override
  Map<String, dynamic> toJson() => {'kind': 'budget', 'period': period.name};

  @override
  bool operator ==(Object other) =>
      other is BudgetAlertTarget && other.period == period;

  @override
  int get hashCode => period.hashCode;
}

/// Structural identity supplied by Rust, including its resolved connection key.
final class AlertConditionKey {
  const AlertConditionKey({
    required this.provider,
    required this.accountId,
    required this.connection,
    this.historyOwner,
    required this.target,
  });

  final String provider;
  final String accountId;
  final String connection;
  final HistoryOwner? historyOwner;
  final AlertConditionTarget target;

  factory AlertConditionKey.fromJson(Map<String, dynamic> json) =>
      AlertConditionKey(
        provider: json['provider'] as String,
        accountId: json['accountId'] as String,
        connection: json['connection'] as String,
        historyOwner:
            json['historyOwner'] == null
                ? null
                : HistoryOwner.fromJson(_jsonMap(json['historyOwner'])),
        target: AlertConditionTarget.fromJson(_jsonMap(json['target'])),
      );

  Map<String, dynamic> toJson() => {
    'provider': provider,
    'accountId': accountId,
    'connection': connection,
    if (historyOwner != null) 'historyOwner': historyOwner!.toJson(),
    'target': target.toJson(),
  };

  @override
  bool operator ==(Object other) =>
      other is AlertConditionKey &&
      other.provider == provider &&
      other.accountId == accountId &&
      other.connection == connection &&
      other.historyOwner == historyOwner &&
      other.target == target;

  @override
  int get hashCode =>
      Object.hash(provider, accountId, connection, historyOwner, target);
}

enum AlertConditionState { crossed, clear, unknown }

/// Rust's observation only; decoding never evaluates a threshold in Dart.
final class AlertCondition {
  const AlertCondition.crossed({required this.key, required AlertSummary alert})
    : state = AlertConditionState.crossed,
      alert = alert;

  const AlertCondition.clear({required this.key})
    : state = AlertConditionState.clear,
      alert = null;

  const AlertCondition.unknown({required this.key})
    : state = AlertConditionState.unknown,
      alert = null;

  final AlertConditionKey key;
  final AlertConditionState state;
  final AlertSummary? alert;

  factory AlertCondition.fromJson(Map<String, dynamic> json) {
    final key = AlertConditionKey.fromJson(_jsonMap(json['key']));
    final state = AlertConditionState.values.byName(json['state'] as String);
    if (state != AlertConditionState.crossed && json.containsKey('alert')) {
      throw const FormatException('Only a crossed condition carries an alert.');
    }
    return switch (state) {
      AlertConditionState.crossed => AlertCondition.crossed(
        key: key,
        alert: AlertSummary.fromJson(_jsonMap(json['alert'])),
      ),
      AlertConditionState.clear => AlertCondition.clear(key: key),
      AlertConditionState.unknown => AlertCondition.unknown(key: key),
    };
  }

  Map<String, dynamic> toJson() => {
    'key': key.toJson(),
    'state': state.name,
    if (alert != null) 'alert': alert!.toJson(),
  };
}

class WatchSummary {
  const WatchSummary({
    required this.todayUsedPercent,
    required this.weekUsedPercent,
    required this.status,
  });

  final double? todayUsedPercent;
  final double? weekUsedPercent;
  final ProviderStatus status;

  factory WatchSummary.fromJson(Map<String, dynamic> json) {
    return WatchSummary(
      todayUsedPercent: (json['todayUsedPercent'] as num?)?.toDouble(),
      weekUsedPercent: (json['weekUsedPercent'] as num?)?.toDouble(),
      status: _statusFromJson(json['status']),
    );
  }

  Map<String, dynamic> toJson() => {
    'todayUsedPercent': todayUsedPercent,
    'weekUsedPercent': weekUsedPercent,
    'status': status.name,
  };

  WatchSummary _withStatus(ProviderStatus value) {
    return WatchSummary(
      todayUsedPercent: todayUsedPercent,
      weekUsedPercent: weekUsedPercent,
      status: value,
    );
  }
}

/// Display name for a raw provider key (`cursor` → `Cursor`).
String providerDisplayLabel(String provider) => switch (provider) {
  'openai' => 'OpenAI',
  'codex' => 'Codex',
  'claude' => 'Claude',
  'cursor' => 'Cursor',
  'mock' => 'Mock',
  'openrouter' ||
  'google' ||
  'deepseek' => providerFamilyLabel(providerFamilyOf(provider)!),
  _ => provider,
};

/// Device-local wall clock for sync / reset labels.
String formatLocal(DateTime value) {
  final local = value.toLocal();
  return local.toIso8601String().split('.').first.replaceFirst('T', ' ');
}

/// UTC form for tooltips / secondary disclosure.
String formatUtc(DateTime value) {
  final utc = value.toUtc();
  final date = utc.toIso8601String().split('.').first.replaceFirst('T', ' ');
  return '$date UTC';
}

String formatUtcDay(DateTime value) =>
    value.toUtc().toIso8601String().split('T').first;

/// A reported count, grouped exactly as a balance is — one rule, one
/// implementation (`_groupDigits`).
String formatCount(int? value) {
  if (value == null) {
    return 'Unknown';
  }

  return _groupDigits(value.toString());
}

ProviderStatus _statusFromJson(Object? value) {
  return switch (value as String) {
    'ok' => ProviderStatus.ok,
    'warning' => ProviderStatus.warning,
    'error' => ProviderStatus.error,
    'rateLimited' => ProviderStatus.rateLimited,
    'authRequired' => ProviderStatus.authRequired,
    'stale' => ProviderStatus.stale,
    _ => ProviderStatus.unknown,
  };
}

DateTime? _optionalDateTime(Object? value) {
  if (value == null) {
    return null;
  }

  return DateTime.parse(value as String);
}

Map<String, dynamic> _jsonMap(Object? value) {
  return Map<String, dynamic>.from(value as Map);
}

List<T> _jsonList<T>(
  Object? value,
  T Function(Map<String, dynamic> json) decode,
) {
  return (value as List)
      .map((item) => decode(_jsonMap(item)))
      .toList(growable: false);
}
