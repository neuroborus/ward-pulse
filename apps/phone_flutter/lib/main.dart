import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';

import 'app/ward_pulse_app.dart';
import 'dashboard/dashboard_repository.dart';
import 'dashboard/gemini_monitoring_connection.dart';
import 'dashboard/phone_live_bindings.dart';
import 'settings/alert_notification_preferences.dart';
import 'settings/alert_threshold_preferences.dart';
import 'settings/recovery_notification_preferences.dart';
import 'settings/refresh_interval_preferences.dart';
import 'settings/watch_ring_preferences.dart';
import 'widget/phone_widget_preferences.dart';
import 'widget/phone_widget_sync.dart';
import 'sync/alert_notifications.dart';
import 'sync/data_mode.dart';
import 'sync/gemini_apps_browser.dart';
import 'sync/headless_provider_sync.dart';
import 'sync/notification_coordinator.dart';
import 'sync/provider_sync_scheduler.dart';
import 'sync/recovery_notifications.dart';
import 'sync/recovery_wake.dart';
import 'sync/recovery_watchlist.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await HeadlessProviderSync.ensureInitialized();
  final geminiAuthorizer =
      kDebugMode && !kIsWeb && defaultTargetPlatform == TargetPlatform.android
          ? const MethodChannelGeminiMonitoringAuthorizer()
          : null;
  final live = PhoneLiveBindings.create(
    geminiAppsBrowser: const MethodChannelGeminiAppsBrowser(),
    geminiAuthorizer: geminiAuthorizer?.authorize,
    cancelGeminiAuthorization: geminiAuthorizer?.cancel,
  );

  final notifications = PhoneNotificationCoordinator();

  runApp(
    WardPulseApp(
      credentialStore: live.credentialStore,
      rejectionNotices: live.rejectionNotices,
      codexAccountService: live.codexAccountService,
      claudeAccountService: live.claudeAccountService,
      claudePlanPaused: live.claudePlanPaused,
      enabledConnections: live.enabledConnections,
      geminiMonitoringAction: live.geminiMonitoring?.action,
      geminiAppsImport: live.geminiAppsImport,
      foregroundReportingChecks: live.foregroundReportingChecks,
      refreshIntervalStore: SecureRefreshIntervalPreferenceStore(),
      watchRingPreferenceStore: SecureWatchRingPreferenceStore(),
      phoneWidgetPreferenceStore: SecurePhoneWidgetPreferenceStore(),
      phoneWidgetSyncService: HomeWidgetPhoneWidgetSyncService(),
      alertThresholdStore: SecureAlertThresholdPreferenceStore(),
      alertNotificationStore: SecureAlertNotificationPreferenceStore(),
      alertConditionStore: SecureAlertConditionStore(),
      notificationCoordinator: notifications,
      alertNotifier: LocalAlertNotifier(coordinator: notifications),
      syncScheduler: TimerProviderSyncScheduler(),
      debugDataAvailable: kDebugMode,
      modeAuthority: MethodChannelDataModeAuthority(),
      prepareLive: live.retirePausedClaudePlan,
      recoveryWatchlistStore: SecureRecoveryWatchlistStore(
        postLedger: NativeRecoveryPostLedger(platform: live.cachePlatform),
      ),
      recoveryNotificationStore: SecureRecoveryNotificationPreferenceStore(
        platform: live.cachePlatform,
      ),
      recoveryNotifier: LocalRecoveryNotifier(coordinator: notifications),
      recoveryWake: const WorkmanagerRecoveryWakeScheduler(),
      repository: live.repository,
      mockRepository:
          kDebugMode
              ? DemoDashboardRepository(
                debugSeed: const String.fromEnvironment('WARD_PULSE_MOCK_SEED'),
                debugAnchor:
                    const bool.hasEnvironment('WARD_PULSE_MOCK_ANCHOR')
                        ? const String.fromEnvironment('WARD_PULSE_MOCK_ANCHOR')
                        : null,
              )
              : null,
      demoRepository: DemoDashboardRepository.product(),
    ),
  );
}
