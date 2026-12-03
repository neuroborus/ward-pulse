use serde::{Deserialize, Serialize};

use super::{connection, legacy, HistoryOwner, ProviderKind};

/// A grouping for presentation, never an account or authorization scope.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProviderFamily {
    OpenAi,
    Anthropic,
    Cursor,
    OpenRouter,
    Google,
    DeepSeek,
}

impl ProviderFamily {
    pub const fn display_label(self) -> &'static str {
        match self {
            Self::OpenAi => "OpenAI",
            Self::Anthropic => "Anthropic",
            Self::Cursor => "Cursor",
            Self::OpenRouter => "OpenRouter",
            Self::Google => "Google",
            Self::DeepSeek => "DeepSeek",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ConnectionKind {
    Plan,
    Platform,
}

/// A reporting source. Siblings may share both family and connection kind.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ProviderConnectionId {
    OpenAiPlan,
    OpenAiPlatform,
    AnthropicPlan,
    AnthropicPlatform,
    CursorPlan,
    CursorPlatform,
    OpenRouterPlan,
    OpenRouterPlatform,
    GoogleGeminiAppsPlan,
    GoogleAntigravityPlan,
    GoogleGeminiApiPlatform,
    DeepSeekPlan,
    DeepSeekPlatform,
}

impl ProviderConnectionId {
    /// All recognized keys, including sources without registered adapters.
    pub const ALL: [Self; 13] = [
        Self::OpenAiPlan,
        Self::OpenAiPlatform,
        Self::AnthropicPlan,
        Self::AnthropicPlatform,
        Self::CursorPlan,
        Self::CursorPlatform,
        Self::OpenRouterPlan,
        Self::OpenRouterPlatform,
        Self::GoogleGeminiAppsPlan,
        Self::GoogleAntigravityPlan,
        Self::GoogleGeminiApiPlatform,
        Self::DeepSeekPlan,
        Self::DeepSeekPlatform,
    ];

    pub fn from_storage_key(key: &str) -> Option<Self> {
        Self::ALL.into_iter().find(|id| id.storage_key() == key)
    }

    fn uses_legacy_identity(self) -> bool {
        ProviderIdentity::from(self.wire_provider())
            .legacy_alert_connection()
            .is_some()
    }

    pub const fn family(self) -> ProviderFamily {
        self.descriptor().0
    }

    pub const fn kind(self) -> ConnectionKind {
        self.descriptor().1
    }

    pub const fn storage_key(self) -> &'static str {
        self.descriptor().2
    }

    pub const fn wire_provider(self) -> ProviderKind {
        self.descriptor().3
    }

    const fn descriptor(self) -> (ProviderFamily, ConnectionKind, &'static str, ProviderKind) {
        use ConnectionKind::{Plan, Platform};
        use ProviderFamily as Family;
        use ProviderKind as Wire;

        match self {
            Self::OpenAiPlan => (Family::OpenAi, Plan, connection::CODEX_PLAN, Wire::Codex),
            Self::OpenAiPlatform => (
                Family::OpenAi,
                Platform,
                connection::OPENAI_PLATFORM,
                Wire::OpenAi,
            ),
            Self::AnthropicPlan => (
                Family::Anthropic,
                Plan,
                connection::CLAUDE_PLAN,
                Wire::Claude,
            ),
            Self::AnthropicPlatform => (
                Family::Anthropic,
                Platform,
                connection::ANTHROPIC_PLATFORM,
                Wire::Claude,
            ),
            Self::CursorPlan => (Family::Cursor, Plan, connection::CURSOR_PLAN, Wire::Cursor),
            Self::CursorPlatform => (
                Family::Cursor,
                Platform,
                connection::CURSOR_PLATFORM,
                Wire::Cursor,
            ),
            Self::OpenRouterPlan => (
                Family::OpenRouter,
                Plan,
                "openrouter.plan",
                Wire::OpenRouter,
            ),
            Self::OpenRouterPlatform => (
                Family::OpenRouter,
                Platform,
                "openrouter.platform",
                Wire::OpenRouter,
            ),
            Self::GoogleGeminiAppsPlan => (
                Family::Google,
                Plan,
                "google.gemini-apps.plan",
                Wire::Google,
            ),
            Self::GoogleAntigravityPlan => (
                Family::Google,
                Plan,
                "google.antigravity.plan",
                Wire::Google,
            ),
            Self::GoogleGeminiApiPlatform => (
                Family::Google,
                Platform,
                "google.gemini-api.platform",
                Wire::Google,
            ),
            Self::DeepSeekPlan => (Family::DeepSeek, Plan, "deepseek.plan", Wire::DeepSeek),
            Self::DeepSeekPlatform => (
                Family::DeepSeek,
                Platform,
                "deepseek.platform",
                Wire::DeepSeek,
            ),
        }
    }
}

/// Family membership with a retained display/wire token. It proves no source.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(from = "ProviderKind", into = "ProviderKind")]
pub struct ProviderIdentity {
    family: Option<ProviderFamily>,
    legacy: ProviderKind,
}

impl ProviderIdentity {
    pub const fn family(self) -> Option<ProviderFamily> {
        self.family
    }

    /// Compatibility only: do not dispatch source capabilities on this token.
    pub const fn legacy_provider(self) -> ProviderKind {
        self.legacy
    }

    pub const fn display_label(self) -> &'static str {
        match self.legacy {
            ProviderKind::OpenAi => "OpenAI",
            ProviderKind::Codex => "Codex",
            ProviderKind::Claude => "Claude",
            ProviderKind::Cursor => "Cursor",
            ProviderKind::Mock => "Mock",
            ProviderKind::OpenRouter => "OpenRouter",
            ProviderKind::Google => "Google",
            ProviderKind::DeepSeek => "DeepSeek",
        }
    }

    /// Historical alert routing, without an inferred source for ambiguous tokens.
    const fn legacy_alert_connection(self) -> Option<&'static str> {
        match self.legacy {
            ProviderKind::OpenAi => Some(connection::OPENAI_PLATFORM),
            ProviderKind::Codex => Some(connection::CODEX_PLAN),
            ProviderKind::Claude => Some(connection::CLAUDE_PLAN),
            ProviderKind::Cursor => Some(connection::CURSOR_PLAN),
            ProviderKind::Mock => Some(connection::MOCK_PLAN),
            ProviderKind::OpenRouter | ProviderKind::Google | ProviderKind::DeepSeek => None,
        }
    }
}

impl From<ProviderKind> for ProviderIdentity {
    fn from(legacy: ProviderKind) -> Self {
        let family = match legacy {
            ProviderKind::OpenAi | ProviderKind::Codex => Some(ProviderFamily::OpenAi),
            ProviderKind::Claude => Some(ProviderFamily::Anthropic),
            ProviderKind::Cursor => Some(ProviderFamily::Cursor),
            ProviderKind::Mock => None,
            ProviderKind::OpenRouter => Some(ProviderFamily::OpenRouter),
            ProviderKind::Google => Some(ProviderFamily::Google),
            ProviderKind::DeepSeek => Some(ProviderFamily::DeepSeek),
        };
        Self { family, legacy }
    }
}

impl From<ProviderIdentity> for ProviderKind {
    fn from(identity: ProviderIdentity) -> Self {
        identity.legacy
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SourceOrigin {
    Connection(ProviderConnectionId),
    Mock,
    Unresolved,
}

/// Canonical source plus the lossless wire boundary. Neither is authorization.
#[derive(Clone, Debug, PartialEq, Eq, Deserialize, Serialize)]
#[serde(from = "legacy::Source", into = "legacy::Source")]
pub struct ProviderSource {
    provider: ProviderIdentity,
    origin: SourceOrigin,
    connection: Option<String>,
}

impl ProviderSource {
    pub fn connection(id: ProviderConnectionId) -> Self {
        Self::from_legacy(id.wire_provider(), Some(id.storage_key().into()))
    }

    pub fn mock() -> Self {
        Self::from_legacy(ProviderKind::Mock, Some(connection::MOCK_PLAN.into()))
    }

    pub fn provider(&self) -> ProviderIdentity {
        self.provider
    }

    pub fn origin(&self) -> SourceOrigin {
        self.origin
    }

    /// Exact explicit boundary key, including unknown keys; no fallback is invented.
    pub fn explicit_connection(&self) -> Option<&str> {
        self.connection.as_deref()
    }

    pub(crate) fn alert_connection(&self) -> Option<&str> {
        match self.origin {
            SourceOrigin::Connection(id) => Some(id.storage_key()),
            SourceOrigin::Mock => Some(connection::MOCK_PLAN),
            SourceOrigin::Unresolved => {
                let fallback = self.provider.legacy_alert_connection()?;
                if let Some(key) = self.explicit_connection() {
                    let is_new_source = ProviderConnectionId::from_storage_key(key)
                        .is_some_and(|id| !id.uses_legacy_identity());
                    return (!is_new_source).then_some(key);
                }
                Some(fallback)
            }
        }
    }

    /// New-source recovery partitions require a source-bound history owner.
    pub(crate) fn can_observe_recovery(&self, owner: Option<&HistoryOwner>) -> bool {
        let legacy = self.provider.legacy_alert_connection().is_some();
        let owner_names_new_source = owner
            .and_then(|owner| ProviderConnectionId::from_storage_key(&owner.connection))
            .is_some_and(|id| !id.uses_legacy_identity());
        if legacy && !owner_names_new_source && self.alert_connection().is_some() {
            return true;
        }
        matches!((self.origin, owner),
            (SourceOrigin::Connection(id), Some(owner))
                if owner.connection == id.storage_key() && !owner.identity.trim().is_empty())
    }

    pub(crate) fn from_legacy(provider: ProviderKind, connection: Option<String>) -> Self {
        let origin = match connection.as_deref() {
            Some(key) => match ProviderConnectionId::from_storage_key(key) {
                Some(id) if id.wire_provider() == provider => SourceOrigin::Connection(id),
                _ if key == connection::MOCK_PLAN && provider == ProviderKind::Mock => {
                    SourceOrigin::Mock
                }
                _ => SourceOrigin::Unresolved,
            },
            None => match provider {
                ProviderKind::OpenAi => {
                    SourceOrigin::Connection(ProviderConnectionId::OpenAiPlatform)
                }
                ProviderKind::Codex => SourceOrigin::Connection(ProviderConnectionId::OpenAiPlan),
                ProviderKind::Mock => SourceOrigin::Mock,
                ProviderKind::Claude
                | ProviderKind::Cursor
                | ProviderKind::OpenRouter
                | ProviderKind::Google
                | ProviderKind::DeepSeek => SourceOrigin::Unresolved,
            },
        };
        Self {
            provider: provider.into(),
            origin,
            connection,
        }
    }
}

impl From<legacy::Source> for ProviderSource {
    fn from(source: legacy::Source) -> Self {
        Self::from_legacy(source.provider, source.connection)
    }
}

impl From<ProviderSource> for legacy::Source {
    fn from(source: ProviderSource) -> Self {
        Self {
            provider: source.provider.legacy,
            connection: source.connection,
        }
    }
}
