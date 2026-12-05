import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kDebugMode, kIsWeb;

import '../sync/poll_cadence.dart';
import 'claude_plan_policy.dart';

/// A presentation group shared by sources with independent authorization.
enum ProviderFamily { openai, anthropic, cursor, openrouter, google, deepseek }

enum ConnectionKind { plan, platform }

const anthropicReportingKeyGuidance =
    'Use an ordinary organization-scoped API key with reporting access. '
    'Replace Console Admin keys; WardPulse does not accept them for reporting.';

/// Marker exclusion is product policy, not proof of a candidate's access rights.
String? validateAnthropicReportingKey(String value) =>
    value.trim().startsWith('sk-ant-admin')
        ? 'Replace this Console Admin key.'
        : null;

/// A reporting source, independent of its presentation family and kind.
enum ProviderConnectionId {
  codexPlan(ProviderFamily.openai, ConnectionKind.plan, 'openai.plan', 'codex'),
  openAiPlatform(
    ProviderFamily.openai,
    ConnectionKind.platform,
    'openai.platform',
    'openai',
  ),
  claudePlan(
    ProviderFamily.anthropic,
    ConnectionKind.plan,
    'anthropic.plan',
    'claude',
  ),
  anthropicPlatform(
    ProviderFamily.anthropic,
    ConnectionKind.platform,
    'anthropic.platform',
    'claude',
  ),
  cursorPlan(
    ProviderFamily.cursor,
    ConnectionKind.plan,
    'cursor.plan',
    'cursor',
  ),
  cursorPlatform(
    ProviderFamily.cursor,
    ConnectionKind.platform,
    'cursor.platform',
    'cursor',
  ),
  openRouterPlan(
    ProviderFamily.openrouter,
    ConnectionKind.plan,
    'openrouter.plan',
    'openrouter',
  ),
  openRouterPlatform(
    ProviderFamily.openrouter,
    ConnectionKind.platform,
    'openrouter.platform',
    'openrouter',
  ),
  googleGeminiAppsPlan(
    ProviderFamily.google,
    ConnectionKind.plan,
    'google.gemini-apps.plan',
    'google',
    planProductLabel: 'Gemini Apps',
  ),
  googleAntigravityPlan(
    ProviderFamily.google,
    ConnectionKind.plan,
    'google.antigravity.plan',
    'google',
    planProductLabel: 'Antigravity',
  ),
  googleGeminiApiPlatform(
    ProviderFamily.google,
    ConnectionKind.platform,
    'google.gemini-api.platform',
    'google',
  ),
  deepSeekPlan(
    ProviderFamily.deepseek,
    ConnectionKind.plan,
    'deepseek.plan',
    'deepseek',
  ),
  deepSeekPlatform(
    ProviderFamily.deepseek,
    ConnectionKind.platform,
    'deepseek.platform',
    'deepseek',
  );

  const ProviderConnectionId(
    this.provider,
    this.kind,
    this.storageKey,
    this.wireProvider, {
    this.planProductLabel,
  });

  final ProviderFamily provider;
  final ConnectionKind kind;
  final String storageKey;
  final String wireProvider;

  /// Product name for a Plan source that shares a wire provider with siblings.
  final String? planProductLabel;

  static final _byKey = {for (final id in values) id.storageKey: id};

  /// Decodes a key, including reserved sources with no phone route.
  static ProviderConnectionId? fromStorageKey(String key) => _byKey[key];

  /// Resolves an account source, with historical inference for unique tokens.
  static ProviderConnectionId? fromSnapshot(String provider, String? key) {
    if (key == null) {
      return switch (provider) {
        'openai' => openAiPlatform,
        'codex' => codexPlan,
        _ => null,
      };
    }
    final id = fromStorageKey(key);
    return id?.wireProvider == provider ? id : null;
  }

  /// Matches historical alert routing while requiring new tokens to name a source.
  static String? alertKey(String provider, String? key) {
    final fallback = _legacyAlertKey(provider);
    if (key == null) return fallback;
    final id = fromStorageKey(key);
    if (fallback == null ||
        (id != null && _legacyAlertKey(id.wireProvider) == null)) {
      return id?.wireProvider == provider ? key : null;
    }
    return key;
  }

  static bool usesLegacyIdentity(String provider) =>
      _legacyAlertKey(provider) != null;

  static String? _legacyAlertKey(String provider) => switch (provider) {
    'codex' => codexPlan.storageKey,
    'openai' => openAiPlatform.storageKey,
    'claude' => claudePlan.storageKey,
    'cursor' => cursorPlan.storageKey,
    'mock' => 'mock.plan',
    _ => null,
  };
}

/// Canonical connection identities shared by Settings, storage, and sync.
abstract final class ProviderConnections {
  static const codexPlan = ProviderConnectionId.codexPlan;
  static const openAiPlatform = ProviderConnectionId.openAiPlatform;
  static const claudePlan = ProviderConnectionId.claudePlan;
  static const anthropicPlatform = ProviderConnectionId.anthropicPlatform;
  static const cursorPlan = ProviderConnectionId.cursorPlan;
  static const cursorPlatform = ProviderConnectionId.cursorPlatform;
  static const openRouterPlan = ProviderConnectionId.openRouterPlan;
  static const openRouterPlatform = ProviderConnectionId.openRouterPlatform;
  static const deepSeekPlatform = ProviderConnectionId.deepSeekPlatform;
}

final class ProviderConnection {
  const ProviderConnection({
    required this.id,
    required this.title,
    required this.subtitle,
    this.secretHint,
    this.displayName,
    this.freshnessNote,
    this.credentialGuidance,
    this.secretValidator,
    this.credentialScopeLabel,
    this.requiresAction = false,
  });

  final ProviderConnectionId id;
  final String title;
  final String subtitle;

  /// Input hint for connections authorized by a pasted secret.
  ///
  /// `null` marks a connection that WardPulse authorizes another way, such as
  /// the Codex subscription sign-in.
  final String? secretHint;

  /// Optional user-defined label for platform API-key connections.
  final String? displayName;

  /// Non-clamping provider freshness guidance shown on the Settings row.
  final String? freshnessNote;

  final String? credentialGuidance;
  final String? Function(String)? secretValidator;
  final String? credentialScopeLabel;

  /// The Providers row is available when its foreground action is registered.
  final bool requiresAction;

  /// Canonical source identity, independent of a saved display name.
  String get sourceTitle =>
      id.kind == ConnectionKind.plan
          ? title
          : '${providerFamilyLabel(id.provider)} · $title';

  String get listTitle {
    final label = displayName?.trim();
    if (label != null && label.isNotEmpty) {
      return label;
    }
    return title;
  }

  String get listSubtitle {
    final note = freshnessNote?.trim();
    if (note == null || note.isEmpty) {
      return subtitle;
    }
    return '$subtitle\n$note';
  }
}

/// Canonical connection catalog shown on the Providers tab.
///
/// [platformLabels] holds stored labels keyed by
/// [ProviderConnectionId.storageKey].
List<ProviderConnection> providerConnectionCatalog({
  Map<String, String?> platformLabels = const {},
  bool debugMode = kDebugMode,
}) {
  return [
    const ProviderConnection(
      id: ProviderConnections.codexPlan,
      title: 'Codex plan',
      subtitle: 'Experimental · plan limits and token activity',
    ),
    ProviderConnection(
      id: ProviderConnections.openAiPlatform,
      title: 'Platform reporting',
      subtitle: 'Admin API key · stored on this phone',
      secretHint: 'sk-admin-…',
      displayName:
          platformLabels[ProviderConnections.openAiPlatform.storageKey],
    ),
    const ProviderConnection(
      id: ProviderConnections.claudePlan,
      title: 'Claude plan',
      subtitle: 'Experimental · Claude Code OAuth sign-in',
    ),
    ProviderConnection(
      id: ProviderConnections.anthropicPlatform,
      title: 'Organization reporting',
      subtitle:
          'Ordinary organization key with reporting access · no Admin keys',
      secretHint: 'API key',
      displayName:
          platformLabels[ProviderConnections.anthropicPlatform.storageKey],
      credentialGuidance:
          '$anthropicReportingKeyGuidance '
          'The key is encrypted on this phone and sent only to Anthropic.',
      secretValidator: validateAnthropicReportingKey,
    ),
    const ProviderConnection(
      id: ProviderConnections.cursorPlan,
      title: 'Cursor plan',
      subtitle: 'Experimental · dashboard sign-in',
    ),
    ProviderConnection(
      id: ProviderConnections.cursorPlatform,
      title: 'Team Admin API',
      subtitle: 'Team key with reporting access',
      secretHint: 'API key',
      displayName:
          platformLabels[ProviderConnections.cursorPlatform.storageKey],
      freshnessNote: PollCadence.cursorFreshnessNote,
    ),
    if (debugMode)
      ProviderConnection(
        id: ProviderConnections.openRouterPlan,
        title: 'OpenRouter plan',
        subtitle: 'Experimental · daily free-model requests',
        secretHint: 'Standard API key',
        displayName:
            platformLabels[ProviderConnections.openRouterPlan.storageKey],
        credentialGuidance:
            'Create a dedicated, revocable OpenRouter standard API key. It can '
            'make billable inference calls. WardPulse encrypts it on this '
            'phone and uses it only to read your daily free-model request counts.',
      ),
    if (debugMode)
      ProviderConnection(
        id: ProviderConnections.openRouterPlatform,
        title: 'Workspace reporting',
        subtitle: 'Experimental · workspace activity',
        secretHint: 'Management key',
        displayName:
            platformLabels[ProviderConnections.openRouterPlatform.storageKey],
        credentialScopeLabel: 'Workspace ID',
        credentialGuidance:
            'In your OpenRouter workspace, open Keys → Management keys. '
            'Create an expiring workspace-scoped Read only management key '
            'and enter it with that workspace’s ID. The key is encrypted on '
            'this phone and sent only to OpenRouter.',
      ),
    if (debugMode)
      const ProviderConnection(
        id: ProviderConnectionId.googleGeminiAppsPlan,
        title: 'Gemini Apps Plan',
        subtitle: 'Experimental · import plan limits from Firefox',
        requiresAction: true,
      ),
    if (debugMode)
      const ProviderConnection(
        id: ProviderConnectionId.googleGeminiApiPlatform,
        title: 'Gemini API',
        subtitle: 'Experimental · project request history',
        requiresAction: true,
      ),
    if (debugMode)
      ProviderConnection(
        id: ProviderConnections.deepSeekPlatform,
        title: 'Platform wallet',
        subtitle: 'Experimental · prepaid balance',
        secretHint: 'Platform API key',
        displayName:
            platformLabels[ProviderConnections.deepSeekPlatform.storageKey],
        credentialGuidance:
            'Create a dedicated, revocable DeepSeek Platform key. It can '
            'make billable inference calls. WardPulse encrypts it on this '
            'phone and uses it only to read your DeepSeek balance.',
      ),
  ];
}

/// Effective registrations shared by repository wiring and automatic polling.
Set<ProviderConnectionId> livePhoneConnections({
  bool claudePlanPaused = claudePlanPausedInBuild,
  bool debugMode = kDebugMode,
}) => Set.unmodifiable([
  ProviderConnections.codexPlan,
  ProviderConnections.openAiPlatform,
  if (!claudePlanPaused) ProviderConnections.claudePlan,
  ProviderConnections.anthropicPlatform,
  ProviderConnections.cursorPlan,
  ProviderConnections.cursorPlatform,
  if (debugMode) ProviderConnections.openRouterPlan,
  if (debugMode) ProviderConnections.openRouterPlatform,
  if (debugMode && !kIsWeb && Platform.isAndroid)
    ProviderConnectionId.googleGeminiAppsPlan,
  if (debugMode) ProviderConnections.deepSeekPlatform,
]);

/// The family a snapshot's provider belongs to, or `null` for one this build
/// does not know.
///
/// A subscription and the reporting key beside it are the same family: `codex`
/// and `openai` are both OpenAI, `claude` and `anthropic` both Anthropic. The
/// Providers tab shows one card per family, so this is how account data reaches
/// the card that speaks for it.
///
/// Family recognition does not qualify a source or register a phone route.
ProviderFamily? providerFamilyOf(String provider) {
  return switch (provider) {
    'openai' || 'codex' => ProviderFamily.openai,
    'anthropic' || 'claude' => ProviderFamily.anthropic,
    'cursor' => ProviderFamily.cursor,
    'openrouter' => ProviderFamily.openrouter,
    'google' => ProviderFamily.google,
    'deepseek' => ProviderFamily.deepseek,
    _ => null,
  };
}

String providerFamilyLabel(ProviderFamily provider) {
  return switch (provider) {
    ProviderFamily.openai => 'OpenAI',
    ProviderFamily.anthropic => 'Anthropic',
    ProviderFamily.cursor => 'Cursor',
    ProviderFamily.openrouter => 'OpenRouter',
    ProviderFamily.google => 'Google',
    ProviderFamily.deepseek => 'DeepSeek',
  };
}

/// Sentence case, to follow a family label (`Anthropic platform`, `Cursor plan`).
String connectionKindLabel(ConnectionKind kind) {
  return switch (kind) {
    ConnectionKind.plan => 'plan',
    ConnectionKind.platform => 'platform',
  };
}
