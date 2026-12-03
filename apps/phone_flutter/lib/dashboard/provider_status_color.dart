import 'package:flutter/material.dart';

import '../providers/provider_connection.dart';
import 'dashboard_models.dart';

/// Watch-ring family accents for phone multi-provider metrics (not chrome).
const _familyCodex = Color(0xFF65D78A);
const _familyClaude = Color(0xFFE8915A);
const _familyCursor = Color(0xFF67E8D4);
const _familyOpenAi = Color(0xFF65D78A);
const _familyOpenRouter = Color(0xFFDC4AA7);
const _familyGoogle = Color(0xFF4086EF);
const _familyDeepSeek = Color(0xFF6A6DFF);
const _antigravityMetric = Color(0xFF9F79D9);

/// The Cursor plan's own models — the one pool that leaves the family colour
/// (`WATCH_RING_DESIGN.md`, Split band).
const familyCursorOwnColor = Color(0xFF7E93B8);

/// The Codex plan's Spark limit — the one limit that leaves the family colour
/// (`WATCH_RING_DESIGN.md`, Split band).
const familyCodexSparkColor = Color(0xFF186020);

/// The independent included Fable weekly sub-cap, not the ordinary Claude family.
const familyClaudeFableColor = Color(0xFFFF603D);

/// Demo data keeps the blue it has always had; it is not an unresolved family.
const _familyMock = Color(0xFF8AB4F8);

/// Deliberately colourless: an id that names no family should not ship.
const familyFallbackColor = Color(0xFF8A968F);

Color providerStatusColor(ColorScheme colors, ProviderStatus status) {
  return switch (status) {
    // Follows olive chrome primary — not Codex/OpenAI green.
    ProviderStatus.ok => colors.primary,
    ProviderStatus.warning ||
    ProviderStatus.rateLimited ||
    ProviderStatus.stale => colors.tertiary,
    ProviderStatus.error || ProviderStatus.authRequired => colors.error,
    ProviderStatus.unknown => colors.outline,
  };
}

/// Fill and ink for a status chip, as one pair so the two cannot drift apart.
///
/// [providerStatusColor] is an ink color — right for a glyph, wrong as a fill:
/// `outline` behind text has no partner in the scheme, and Material's `Badge`
/// defaults its label to `onError`, which suits only the two statuses that
/// paint themselves `error`. Container roles are the scheme's own answer for a
/// tinted chip: each carries its own legible ink in both themes.
({Color fill, Color ink}) providerStatusChipColors(
  ColorScheme colors,
  ProviderStatus status,
) {
  return switch (status) {
    ProviderStatus.ok => (
      fill: colors.primaryContainer,
      ink: colors.onPrimaryContainer,
    ),
    ProviderStatus.warning ||
    ProviderStatus.rateLimited ||
    ProviderStatus.stale => (
      fill: colors.tertiaryContainer,
      ink: colors.onTertiaryContainer,
    ),
    ProviderStatus.error || ProviderStatus.authRequired => (
      fill: colors.errorContainer,
      ink: colors.onErrorContainer,
    ),
    ProviderStatus.unknown => (
      fill: colors.surfaceContainerHighest,
      ink: colors.onSurfaceVariant,
    ),
  };
}

/// Accent for a provider family (see `PHONE_DASHBOARD_DESIGN.md`).
Color providerFamilyColor(String provider) {
  return switch (provider) {
    'openai' => _familyOpenAi,
    'codex' => _familyCodex,
    'claude' => _familyClaude,
    'cursor' => _familyCursor,
    'openrouter' => _familyOpenRouter,
    'google' => _familyGoogle,
    'deepseek' => _familyDeepSeek,
    'mock' => _familyMock,
    _ => familyFallbackColor,
  };
}

/// A source may have an approved metric accent within its family section.
Color? sourceMetricAccent(ProviderConnectionId? source) => switch (source) {
  ProviderConnectionId.googleAntigravityPlan => _antigravityMetric,
  _ => null,
};
