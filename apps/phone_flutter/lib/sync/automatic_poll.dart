import 'dart:async';

import '../providers/budget_declarations.dart';
import '../providers/connection_lifecycle.dart';
import '../providers/provider_connection.dart';
import '../settings/refresh_interval_preferences.dart';
import 'poll_cadence.dart';

enum AutomaticPollOrigin { periodic, resetWake }

/// One load's provenance; the durable admission decision belongs to Android.
final class AutomaticPollContext {
  AutomaticPollContext({
    this.origin = AutomaticPollOrigin.periodic,
    Future<Duration> Function()? readInterval,
    Set<ProviderConnectionId>? enabledConnections,
  }) : _readInterval = readInterval ?? _savedInterval,
       _enabledConnections = enabledConnections;

  static final _key = Object();
  static final _routesKey = Object();
  static AutomaticPollContext? get current =>
      Zone.current[_key] as AutomaticPollContext?;
  static const _resetInterval = Duration(
    minutes: PollCadence.minRefreshMinutes,
  );
  final AutomaticPollOrigin origin;
  final Future<Duration> Function() _readInterval;
  final Set<ProviderConnectionId>? _enabledConnections;
  Set<ProviderConnectionId>? get _activeRoutes =>
      identical(current, this)
          ? (Zone.current[_routesKey] as Set<ProviderConnectionId>?) ??
              _enabledConnections
          : _enabledConnections;
  final skipped = <String, ConnectionCacheRead>{};
  final attempted = <String>{};
  final admittedVersions = <String, CredentialVersion>{};
  final retainedAccountIds = <String, Set<String>>{};

  /// Confirmed native cadence anchors by connection, including corrections.
  final automaticAt = <String, DateTime>{};

  /// Native observation order of each [automaticAt] sample, so competing
  /// loads resolve by when Android claimed cadence, not when Dart started.
  final samples = <String, int>{};
  bool get whollySkipped => skipped.isNotEmpty && attempted.isEmpty;

  /// An established widget can keep its frame when an automatic report is
  /// due later. Foreground-only cache reads have no automatic deadline.
  bool get allAutomaticReportsDeferred =>
      attempted.isEmpty &&
      skipped.values.any((reading) => reading.nextEligible != null);

  static Future<Duration> _savedInterval() async =>
      (await SecureRefreshIntervalPreferenceStore().read()).interval;

  Future<Duration?> interval(String connection) async {
    if (origin == AutomaticPollOrigin.resetWake)
      return resetInterval(connection, enabledConnections: _activeRoutes);
    final floor = _floor(connection, _activeRoutes);
    return floor == null ? null : _floored(await _readInterval(), floor);
  }

  /// Legacy windows without a connection keep the global reset interval.
  /// A named connection needs automatic guidance before booking a reset wake.
  static Duration? resetInterval(
    String? connection, {
    Set<ProviderConnectionId>? enabledConnections,
  }) {
    if (connection == null) return _resetInterval;
    final floor = _floor(connection, enabledConnections);
    return floor == null ? null : _floored(_resetInterval, floor);
  }

  /// Earliest reset wake for a connection whose native anchor was observed.
  DateTime? resetEligibleAt(String connection) {
    final anchor = automaticAt[connection];
    if (anchor == null) return null;
    final interval = resetInterval(
      connection,
      enabledConnections: _activeRoutes,
    );
    return interval == null ? null : anchor.add(interval);
  }

  static Duration? _floor(
    String connection,
    Set<ProviderConnectionId>? enabledConnections,
  ) {
    final id = ProviderConnectionId.fromStorageKey(connection);
    if (!(enabledConnections ?? livePhoneConnections()).contains(id))
      return null;
    return BudgetDeclarations.current.automaticPollMinimumOf(connection);
  }

  static Duration _floored(Duration preferred, Duration floor) =>
      preferred < floor ? floor : preferred;

  Future<T> run<T>(
    Future<T> Function() load, {
    Set<ProviderConnectionId>? enabledConnections,
  }) => runZoned(
    load,
    zoneValues: {_key: this, _routesKey: enabledConnections ?? _activeRoutes},
  );

  bool observes(String connection) => !skipped.containsKey(connection);
}

/// Selects cached data without a provider response or failure.
sealed class ConnectionCacheRead implements Exception {
  const ConnectionCacheRead(this.connection, this.version, {this.cacheOrder});
  final String connection;
  final CredentialVersion version;
  DateTime? get nextEligible => null;

  /// The native cache order observed at admission, when available.
  final String? cacheOrder;
}

final class ForegroundReportNotRequested extends ConnectionCacheRead {
  const ForegroundReportNotRequested(super.connection, super.version);
}

/// A denied automatic start is neither a provider response nor a failure.
final class AutomaticPollSkipped extends ConnectionCacheRead {
  const AutomaticPollSkipped(
    super.connection,
    super.version,
    this.nextEligible, {
    super.cacheOrder,
  });

  /// Null when the route has no automatic cadence.
  @override
  final DateTime? nextEligible;
}

final class AutomaticPollUnavailable implements Exception {
  const AutomaticPollUnavailable(this.connection, this.version);
  final String connection;
  final CredentialVersion version;
}
