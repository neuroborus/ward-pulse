import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../dashboard/dashboard_models.dart';
import '../providers/provider_connection.dart';
import '../settings/alert_notification_preferences.dart';
import '../settings/alert_threshold_preferences.dart';
import 'notification_coordinator.dart';
import 'automatic_poll.dart';
import 'data_mode.dart';

abstract interface class AlertConditionStore {
  Future<bool> read(AlertConditionKey key);
  Future<void> write(AlertConditionKey key, bool consumed);
}

final class SecureAlertConditionStore implements AlertConditionStore {
  SecureAlertConditionStore({FlutterSecureStorage? storage})
    : _storage = storage ?? const FlutterSecureStorage();

  final FlutterSecureStorage _storage;
  String _key(AlertConditionKey key) =>
      'wardpulse.alerts.consumed.${alertNotificationTag(key)}';

  @override
  Future<bool> read(AlertConditionKey key) async {
    final stored = await _storage.read(key: _key(key));
    if (stored == null) return false;
    if (stored == 'true') return true;
    throw const FormatException('Invalid alert bookkeeping.');
  }

  @override
  Future<void> write(AlertConditionKey key, bool consumed) =>
      consumed
          ? _storage.write(key: _key(key), value: 'true')
          : _storage.delete(key: _key(key));
}

final class DisabledAlertConditionStore implements AlertConditionStore {
  const DisabledAlertConditionStore();

  @override
  Future<bool> read(AlertConditionKey key) async => true;

  @override
  Future<void> write(AlertConditionKey key, bool consumed) async {}
}

abstract interface class AlertNotifier {
  /// Initializes the plugin and checks permission without requesting it.
  Future<bool> canPost();
  Future<bool> requestPermission();
  Future<void> notify(
    AlertConditionKey key, {
    required String title,
    required String body,
  });
}

final class SilentAlertNotifier implements AlertNotifier {
  const SilentAlertNotifier();

  @override
  Future<bool> canPost() async => false;
  @override
  Future<bool> requestPermission() async => true;
  @override
  Future<void> notify(
    AlertConditionKey key, {
    required String title,
    required String body,
  }) async {}
}

final class LocalAlertNotifier implements AlertNotifier {
  LocalAlertNotifier({
    FlutterLocalNotificationsPlugin? plugin,
    PhoneNotificationCoordinator? coordinator,
  }) : _coordinator =
           coordinator ?? PhoneNotificationCoordinator(plugin: plugin);

  final PhoneNotificationCoordinator _coordinator;

  @override
  Future<bool> canPost() async {
    await _coordinator.ensureReady();
    return await _coordinator.android?.areNotificationsEnabled() ?? false;
  }

  @override
  Future<bool> requestPermission() async {
    await _coordinator.ensureReady();
    return await _coordinator.android?.requestNotificationsPermission() ??
        false;
  }

  // canPost prepares the plugin before the caller's final ownership/preference
  // guard. There is no further asynchronous setup between that guard and show.
  @override
  Future<void> notify(
    AlertConditionKey key, {
    required String title,
    required String body,
  }) => _coordinator.plugin.show(
    id: alertNotificationId,
    title: title,
    body: body,
    notificationDetails: NotificationDetails(
      android: AndroidNotificationDetails(
        alertNotificationChannel.id,
        alertNotificationChannel.name,
        channelDescription: alertNotificationChannel.description,
        sound: phoneNotificationSound,
        tag: alertNotificationTag(key),
        category: AndroidNotificationCategory.status,
      ),
    ),
  );
}

const alertNotificationId = 0;
const alertNotificationBody = 'Reached your alert threshold.';

/// Formats the configured boundary from the settings used for evaluation.
String alertNotificationBodyFor(
  AlertConditionKey key,
  AlertThresholdPreferences? alertThresholds,
) {
  // Rust has already resolved legacy connections into this structural key.
  final rules = alertThresholds?.connections[key.connection];
  if (rules == null) return alertNotificationBody;
  final threshold = switch (key.target) {
    AllowanceAlertTarget(:final source, :final id) => switch (source) {
      AllowanceSource.plan => rules.planWindows[id] ?? rules.plan,
      AllowanceSource.purchased => rules.purchased,
    },
    BudgetAlertTarget(:final period) => switch (period) {
      AlertBudgetPeriod.today => rules.today,
      AlertBudgetPeriod.week => rules.week,
      AlertBudgetPeriod.month => rules.month,
    },
  };
  final at = threshold.at;
  if (at == null || at < 0 || at > 100) return alertNotificationBody;
  return 'Reached your alert threshold: ${alertUsedToRemaining(at)}% left.';
}

/// Canonical typed-key JSON avoids delimiter ambiguity. This is addressing,
/// never eligibility; account identifiers do not appear in notification text.
String alertNotificationTag(AlertConditionKey key) =>
    'wardpulse.alert.${sha256.convert(utf8.encode(jsonEncode(key.toJson())))}';

String alertNotificationTitle(
  DashboardSnapshot snapshot,
  AlertConditionKey key,
) {
  final target = key.target;
  var label = switch (target) {
    BudgetAlertTarget(:final period) => switch (period) {
      AlertBudgetPeriod.today => 'Today budget',
      AlertBudgetPeriod.week => 'Weekly budget',
      AlertBudgetPeriod.month => 'Monthly budget',
    },
    AllowanceAlertTarget(:final source) =>
      source == AllowanceSource.plan ? 'Plan window' : 'Purchased usage',
  };
  if (target is AllowanceAlertTarget) {
    ProviderSnapshot? account;
    for (final candidate in snapshot.accounts) {
      if (candidate.provider != key.provider ||
          candidate.accountId != key.accountId ||
          candidate.historyOwner != key.historyOwner)
        continue;
      if (candidate.connection == key.connection) {
        account = candidate;
        break;
      }
      // A legacy account can supply copy only when no exact owner is present.
      if (candidate.connection == null) account ??= candidate;
    }
    if (account != null) {
      for (final allowance in account.allowances) {
        if (allowance.source == target.source &&
            allowance.id == target.id &&
            allowance.label.trim().isNotEmpty)
          label = allowance.label.trim();
      }
    }
  }
  return '${_alertProviderLabel(snapshot, key)} · $label';
}

/// Names a budget by its family (`Anthropic`) only when its platform
/// connection, legacy token and an exactly matching account agree.
String _alertProviderLabel(DashboardSnapshot snapshot, AlertConditionKey key) {
  final legacy = providerDisplayLabel(key.provider);
  final connection = ProviderConnectionId.fromStorageKey(key.connection);
  if (key.target is! BudgetAlertTarget ||
      connection == null ||
      connection.kind != ConnectionKind.platform ||
      connection.legacyProvider != key.provider)
    return legacy;
  for (final account in snapshot.accounts) {
    if (account.provider == key.provider &&
        account.accountId == key.accountId &&
        account.historyOwner == key.historyOwner &&
        account.connection == key.connection)
      return providerFamilyLabel(connection.provider);
  }
  return legacy;
}

Future<bool> _alwaysCurrent() async => true;
bool _alwaysAccepted() => true;

/// Consume before posting, with per-condition failure isolation. A successful
/// claim followed by plugin failure/crash can lose delivery until positive clear.
/// The queue is isolate-local: secure storage has no atomic cross-isolate claim,
/// so overlapping workers can duplicate attempts or race clear/consumed writes.
final class AlertNotificationDelivery {
  const AlertNotificationDelivery({
    required this.preferences,
    required this.conditions,
    required this.notifier,
  });

  final AlertNotificationPreferenceStore preferences;
  final AlertConditionStore conditions;
  final AlertNotifier notifier;
  static Future<void>? _pending;

  /// Waits for alert work already queued in this isolate.
  static Future<void> waitForPending() async {
    final pending = _pending;
    if (pending != null) await pending;
  }

  /// [isDeliveryEnabled] gates posting only; accepted observations still update
  /// consumed markers while delivery is off.
  /// [freshConnections] comes from the selected source reports before applying
  /// alert settings or deriving display status.
  /// [alertThresholds] supplies captured settings for copy only.
  Future<void> sync(
    DashboardSnapshot snapshot, {
    required Set<String> freshConnections,
    AlertThresholdPreferences? alertThresholds,
    Future<bool> Function() isCurrent = _alwaysCurrent,
    bool Function() isAccepted = _alwaysAccepted,
    bool Function() isDeliveryEnabled = _alwaysAccepted,
    AutomaticPollContext? poll,
  }) async {
    if (DataModeOperation.current?.allowsLiveWork == false) return;
    if (freshConnections.isEmpty || poll?.whollySkipped == true) return;
    Future<bool> ownsObservation() async =>
        isAccepted() && await isCurrent() && isAccepted();

    final previous = _pending;
    final done = Completer<void>();
    _pending = done.future;
    try {
      if (previous != null) await previous;
      for (final condition in snapshot.alertConditions) {
        if (!freshConnections.contains(condition.key.connection)) continue;
        if (poll?.observes(condition.key.connection) == false) continue;
        if (condition.state == AlertConditionState.unknown) continue;
        try {
          if (!await ownsObservation()) return;
          final crossed = condition.state == AlertConditionState.crossed;
          if (crossed && await conditions.read(condition.key)) continue;
          if (!await DataModeOperation.guardCurrent(() async {
            if (isAccepted()) await conditions.write(condition.key, crossed);
          }, isCurrent: ownsObservation))
            return;
          if (!crossed) continue;
          // Muted/denied crossings are consumed too: enabling delivery later
          // never replays a backlog. A preference read failure cannot post.
          if (!await notifier.canPost()) continue;
          if (!await preferences.read() ||
              !await ownsObservation() ||
              !isDeliveryEnabled())
            continue;
          await DataModeOperation.guardCurrent(
            () async {
              if (!isAccepted() || !isDeliveryEnabled()) return;
              await notifier.notify(
                condition.key,
                title: alertNotificationTitle(snapshot, condition.key),
                body: alertNotificationBodyFor(condition.key, alertThresholds),
              );
            },
            isCurrent:
                () async =>
                    (DataModeOperation.current == null ||
                        await preferences.read()) &&
                    await ownsObservation() &&
                    isDeliveryEnabled(),
          );
        } catch (_) {
          // A failed read/claim suppresses this condition; siblings still run.
        }
      }
    } finally {
      if (identical(_pending, done.future)) _pending = null;
      done.complete();
    }
  }
}
