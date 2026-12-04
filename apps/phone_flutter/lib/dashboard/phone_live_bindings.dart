import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../providers/budget_declarations.dart';
import '../providers/connection_lifecycle.dart';
import '../providers/provider_connection.dart';
import '../providers/connection_rejection_notice.dart';
import '../sync/claude_account_client.dart';
import '../sync/codex_account_client.dart';
import '../sync/data_mode.dart';
import '../sync/gemini_apps_browser.dart';
import '../sync/gemini_monitoring.dart';
import '../sync/openai_reporting_client.dart';
import '../sync/provider_reporting_clients.dart';
import 'connection_snapshot_cache.dart';
import '../providers/claude_account_service.dart';
import '../providers/claude_account_store.dart';
import '../providers/claude_plan_pause.dart';
import '../providers/codex_account_service.dart';
import '../providers/codex_account_store.dart';
import '../providers/provider_credential_store.dart';
import 'codex_dashboard_repository.dart';
import 'dashboard_repository.dart';
import 'foreground_reporting_check.dart';
import 'gemini_apps_import.dart';
import 'gemini_monitoring_connection.dart';
import 'google_plan_connection.dart';
import 'live_provider_stack.dart';
import 'openai_dashboard_repository.dart';

/// Shared live credential + repository wiring for UI and headless sync.
final class PhoneLiveBindings {
  const PhoneLiveBindings({
    required this.credentialStore,
    required this.codexAccountService,
    required this.claudeAccountService,
    required this.repository,
    this.rejectionNotices = const NativeConnectionRejectionNoticeStore(),
    this.claudePlanPaused = claudePlanPausedInBuild,
    Set<ProviderConnectionId>? enabledConnections,
    this.cachePlatform = const MethodChannelConnectionCachePlatform(),
    this.geminiMonitoring,
    this.geminiAppsImport,
    this.foregroundReportingChecks = const {},
    Future<void> Function()? retireClaudePlan,
  }) : _retireClaudePlan = retireClaudePlan,
       _enabledConnections = enabledConnections;

  /// Each source's declared budget periods, loaded once per isolate on first
  /// use; foreground and headless surfaces share this default.
  static BudgetDeclarations get budgetDeclarations =>
      BudgetDeclarations.current;

  final ProviderCredentialStore credentialStore;
  final CodexAccountService codexAccountService;
  final ClaudeAccountService claudeAccountService;
  final DashboardRepository repository;
  final ConnectionRejectionNoticeStore rejectionNotices;
  final GeminiMonitoringConnection? geminiMonitoring;
  final GeminiAppsImport? geminiAppsImport;
  final Map<ProviderConnectionId, ForegroundReportingCheck>
  foregroundReportingChecks;

  final Set<ProviderConnectionId>? _enabledConnections;

  Set<ProviderConnectionId> get enabledConnections =>
      _enabledConnections ??
      livePhoneConnections(claudePlanPaused: claudePlanPaused);

  /// The native engine these bindings prove provenance against.
  final ConnectionCachePlatform cachePlatform;

  /// Whether this build pauses Claude plan; see [claudePlanPausedInBuild].
  final bool claudePlanPaused;
  final Future<void> Function()? _retireClaudePlan;

  /// Locally retires a saved Claude plan credential while the build pauses it.
  ///
  /// The foreground app and headless sync share this one path. A failure never
  /// reaches startup or other sources; a later run retries.
  Future<void> retirePausedClaudePlan() async {
    try {
      await _retireClaudePlan?.call();
    } catch (_) {
      // Durable native cleanup state stays queued for the next run.
    }
  }

  /// [claudePlanPaused] defaults to the build policy; tests pass it explicitly.
  factory PhoneLiveBindings.create({
    bool claudePlanPaused = claudePlanPausedInBuild,
    FlutterSecureStorage? secureStorage,
    ConnectionCachePlatform? cachePlatform,
    CodexAccountClient? codexClient,
    ClaudeAccountClient? claudeClient,
    OpenAiReportingClient? openAiClient,
    AnthropicReportingClient? anthropicClient,
    CursorPlanClient? cursorClient,
    CursorPlatformClient? cursorReportingClient,
    OpenRouterReportingClient? openRouterClient,
    OpenRouterPlanClient? openRouterPlanClient,
    DeepSeekWalletClient? deepSeekWalletClient,
    GeminiMonitoringAuthorizer? geminiAuthorizer,
    Future<void> Function(String action)? cancelGeminiAuthorization,
    GeminiMonitoringClient? geminiMonitoringClient,
    GeminiAppsBrowser? geminiAppsBrowser,
    DateTime Function()? clock,
  }) {
    final platform =
        cachePlatform ?? const MethodChannelConnectionCachePlatform();
    final credentialStore = SecureProviderCredentialStore(
      storage: secureStorage,
      platform: platform,
    );
    final codexStore = SecureCodexAccountStore(
      storage: secureStorage,
      platform: platform,
    );
    final claudeStore = SecureClaudeAccountStore(
      storage: secureStorage,
      platform: platform,
    );
    final caches = <String, ConnectionSnapshotCache>{};
    final routes = livePhoneConnections(claudePlanPaused: claudePlanPaused);
    for (final id in routes) {
      caches[id.storageKey] = ConnectionSnapshotCache(
        connection: id.storageKey,
        platform: platform,
        readCredentialVersion: () async {
          if (id == ProviderConnections.codexPlan)
            return (await codexStore.readVersioned())?.version;
          if (id == ProviderConnections.claudePlan)
            return (await claudeStore.readVersioned())?.version;
          return credentialStore.readVersion(id);
        },
      );
    }
    final codexAccountService = MobileCodexAccountService(
      store: codexStore,
      client: codexClient,
    );
    // Paused builds keep the no-network service and register no Claude source.
    final ClaudeAccountService claudeAccountService =
        routes.contains(ProviderConnections.claudePlan)
            ? MobileClaudeAccountService(
              store: claudeStore,
              client: claudeClient,
            )
            : const EmptyClaudeAccountService();
    final openAi =
        routes.contains(ProviderConnections.openAiPlatform)
            ? openAiDashboardRepository(
              credentialStore: credentialStore,
              client: openAiClient,
              cache: caches[ProviderConnections.openAiPlatform.storageKey],
            )
            : const NoProvidersDashboardRepository();
    final openAiAndCodex =
        routes.contains(ProviderConnections.codexPlan)
            ? codexDashboardRepository(
              accountService: codexAccountService,
              cache: caches[ProviderConnections.codexPlan.storageKey],
              fallback: openAi,
            )
            : openAi;
    const gemini = GeminiMonitoringConnection.source;
    const geminiAppsSource = ProviderConnectionId.googleGeminiAppsPlan;
    final geminiApps =
        routes.contains(geminiAppsSource)
            ? GooglePlanConnection.geminiApps(
              credentialStore: credentialStore,
              platform: platform,
              cache: caches[geminiAppsSource.storageKey],
            )
            : null;
    final geminiCache = ConnectionSnapshotCache(
      connection: gemini.storageKey,
      platform: platform,
      readCredentialVersion: () => credentialStore.readVersion(gemini),
    );
    final foregroundChecks = <ProviderConnectionId, ForegroundReportingCheck>{};
    final repository = buildLiveProviderStack(
      clock: clock,
      caches: caches,
      anthropicReportingClient: anthropicClient,
      cursorSessionClient: cursorClient,
      cursorReportingClient: cursorReportingClient,
      openRouterReportingClient: openRouterClient,
      openRouterPlanClient: openRouterPlanClient,
      deepSeekWalletClient: deepSeekWalletClient,
      registerForegroundCheck:
          (check) => foregroundChecks[check.source] = check,
      credentialStore: credentialStore,
      claudeAccountService: claudeAccountService,
      enabledConnections: routes,
      openAiAndCodex: openAiAndCodex,
    );
    final withGeminiApi = GeminiMonitoringConnection.cachedRepository(
      credentialStore: credentialStore,
      cache: geminiCache,
      fallback: repository,
    );
    return PhoneLiveBindings(
      rejectionNotices: NativeConnectionRejectionNoticeStore(
        platform: platform,
        hidden: {if (claudePlanPaused) ProviderConnections.claudePlan},
      ),
      credentialStore: credentialStore,
      codexAccountService: codexAccountService,
      claudeAccountService: claudeAccountService,
      claudePlanPaused: claudePlanPaused,
      enabledConnections: routes,
      cachePlatform: platform,
      retireClaudePlan: claudePlanPaused ? claudeStore.retire : null,
      foregroundReportingChecks: Map.unmodifiable(foregroundChecks),
      geminiMonitoring:
          !kDebugMode || geminiAuthorizer == null
              ? null
              : GeminiMonitoringConnection(
                credentialStore: credentialStore,
                cache: geminiCache,
                authorize: geminiAuthorizer,
                cancelAuthorization: cancelGeminiAuthorization,
                modeAuthority: MethodChannelDataModeAuthority(
                  platform: platform,
                ),
                client:
                    geminiMonitoringClient ??
                    GeminiMonitoringClient(clock: clock),
              ),
      geminiAppsImport:
          geminiApps == null || geminiAppsBrowser == null
              ? null
              : GeminiAppsImport(
                connection: geminiApps,
                access: credentialStore.credentialAccess(geminiAppsSource)!,
                modeAuthority: MethodChannelDataModeAuthority(
                  platform: platform,
                ),
                browser: geminiAppsBrowser,
                clock: clock,
              ),
      repository:
          geminiApps?.cachedRepository(fallback: withGeminiApi) ??
          withGeminiApi,
    );
  }
}
