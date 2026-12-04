use std::error::Error as StdError;
use std::ffi::{c_char, CStr, CString};
use std::fmt;
use std::ptr;

use ward_pulse_core::alerts::{apply_alert_settings_with_eligibility, ThresholdEligibility};
use ward_pulse_core::model::{
    connection, DashboardSnapshot, ProviderConnectionId, ProviderSnapshot, SourceOrigin,
};
use ward_pulse_core::time::DateTimeUtc;
use ward_pulse_core::{
    build_dashboard_snapshot, exhausted_windows, plan_recoveries, reconcile_plan_recoveries,
    AlertSettings, PendingRecovery, WindowKey,
};
use ward_pulse_providers::anthropic::{
    anthropic_provider_snapshot_from_report_json, claude_provider_snapshot_from_report_json,
    AnthropicReportError, ClaudeReportError,
};
use ward_pulse_providers::cursor::{
    cursor_plan_snapshot_from_report_json, cursor_platform_snapshot_from_report_json,
    CursorPlanReportError, CursorPlatformReportError,
};
use ward_pulse_providers::deepseek::platform::{
    deepseek_platform_snapshot_from_report_json, DeepSeekReportError,
};
use ward_pulse_providers::google::plan::{
    google_plan_snapshot_from_report_json, GooglePlanReportError,
};
use ward_pulse_providers::google::platform::{
    gemini_api_platform_snapshot_from_report_json, GeminiApiReportError,
};
use ward_pulse_providers::mock::{
    debug_multi_provider_dashboard_json, debug_multi_provider_dashboard_json_at,
    mock_provider_snapshot_from_usage_fixture, product_demo_dashboard_json_at,
    DebugDemoDashboardError, MockUsageFixtureError,
};
use ward_pulse_providers::openai::plan::{
    codex_provider_snapshot_from_report_json, CodexReportError,
};
use ward_pulse_providers::openai::{openai_provider_snapshot_from_report_json, OpenAiReportError};
use ward_pulse_providers::openrouter::plan::{
    openrouter_plan_snapshot_from_report_json, OpenRouterPlanError,
};
use ward_pulse_providers::openrouter::platform::{
    openrouter_platform_snapshot_from_report_json, OpenRouterReportError,
};
use ward_pulse_providers::{connection_capabilities, mock_capabilities};

const MOCK_USAGE_TODAY_FIXTURE: &str =
    include_str!("../../../fixtures/providers/mock/usage_today.json");

#[derive(Debug)]
enum DashboardSnapshotJsonError {
    Anthropic(AnthropicReportError),
    Claude(ClaudeReportError),
    Codex(CodexReportError),
    CursorPlan(CursorPlanReportError),
    CursorPlatform(CursorPlatformReportError),
    DebugDemo(DebugDemoDashboardError),
    DeepSeek(DeepSeekReportError),
    Fixture(MockUsageFixtureError),
    GeminiApi(GeminiApiReportError),
    GooglePlan(GooglePlanReportError),
    OpenAi(OpenAiReportError),
    OpenRouter(OpenRouterReportError),
    OpenRouterPlan(OpenRouterPlanError),
    EmptySnapshots,
    Deserialize(serde_json::Error),
    Serialize(serde_json::Error),
    AlertSettings(serde_json::Error),
    PlanRecovery(serde_json::Error),
}

impl fmt::Display for DashboardSnapshotJsonError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Anthropic(error) => {
                write!(formatter, "failed to normalize Anthropic report: {error}")
            }
            Self::Claude(error) => {
                write!(formatter, "failed to normalize Claude report: {error}")
            }
            Self::Codex(error) => {
                write!(formatter, "failed to normalize Codex report: {error}")
            }
            Self::CursorPlan(error) => {
                write!(formatter, "failed to normalize Cursor plan report: {error}")
            }
            Self::CursorPlatform(error) => write!(
                formatter,
                "failed to normalize Cursor platform report: {error}"
            ),
            Self::DebugDemo(error) => write!(formatter, "{error}"),
            Self::DeepSeek(error) => {
                write!(
                    formatter,
                    "failed to normalize DeepSeek balance report: {error}"
                )
            }
            Self::Fixture(error) => {
                write!(formatter, "failed to build dashboard snapshot: {error}")
            }
            Self::GeminiApi(error) => {
                write!(formatter, "failed to normalize Gemini API report: {error}")
            }
            Self::GooglePlan(error) => {
                write!(formatter, "failed to normalize Google Plan report: {error}")
            }
            Self::OpenAi(error) => {
                write!(formatter, "failed to normalize OpenAI report: {error}")
            }
            Self::OpenRouterPlan(error) => {
                write!(
                    formatter,
                    "failed to normalize OpenRouter Plan report: {error}"
                )
            }
            Self::OpenRouter(error) => {
                write!(formatter, "failed to normalize OpenRouter report: {error}")
            }
            Self::EmptySnapshots => formatter.write_str("no dashboard snapshots to merge"),
            Self::Deserialize(error) => {
                write!(
                    formatter,
                    "failed to deserialize dashboard snapshots: {error}"
                )
            }
            Self::Serialize(error) => {
                write!(formatter, "failed to serialize dashboard snapshot: {error}")
            }
            Self::PlanRecovery(error) => {
                write!(formatter, "failed to read a plan recovery request: {error}")
            }
            Self::AlertSettings(error) => {
                write!(formatter, "failed to parse alert settings: {error}")
            }
        }
    }
}

impl StdError for DashboardSnapshotJsonError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        match self {
            Self::Anthropic(error) => Some(error),
            Self::Claude(error) => Some(error),
            Self::Codex(error) => Some(error),
            Self::CursorPlan(error) => Some(error),
            Self::CursorPlatform(error) => Some(error),
            Self::DebugDemo(error) => Some(error),
            Self::DeepSeek(error) => Some(error),
            Self::Fixture(error) => Some(error),
            Self::GeminiApi(error) => Some(error),
            Self::GooglePlan(error) => Some(error),
            Self::OpenAi(error) => Some(error),
            Self::OpenRouter(error) => Some(error),
            Self::OpenRouterPlan(error) => Some(error),
            Self::EmptySnapshots => None,
            Self::Deserialize(error)
            | Self::Serialize(error)
            | Self::AlertSettings(error)
            | Self::PlanRecovery(error) => Some(error),
        }
    }
}

fn dashboard_json(
    generated_at: DateTimeUtc,
    accounts: Vec<ProviderSnapshot>,
) -> Result<String, DashboardSnapshotJsonError> {
    let snapshot = build_dashboard_snapshot(generated_at, accounts);

    serde_json::to_string(&snapshot).map_err(DashboardSnapshotJsonError::Serialize)
}

fn codex_dashboard_snapshot_json(report_json: &str) -> Result<String, DashboardSnapshotJsonError> {
    let report = codex_provider_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::Codex)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn dashboard_snapshot_json() -> Result<String, DashboardSnapshotJsonError> {
    let fixture = mock_provider_snapshot_from_usage_fixture("mock-local", MOCK_USAGE_TODAY_FIXTURE)
        .map_err(DashboardSnapshotJsonError::Fixture)?;

    dashboard_json(fixture.generated_at, vec![fixture.provider_snapshot])
}

fn debug_dashboard_snapshot_json(seed: u64) -> Result<String, DashboardSnapshotJsonError> {
    debug_multi_provider_dashboard_json(seed).map_err(DashboardSnapshotJsonError::DebugDemo)
}

fn openai_dashboard_snapshot_json(report_json: &str) -> Result<String, DashboardSnapshotJsonError> {
    let report = openai_provider_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::OpenAi)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn anthropic_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = anthropic_provider_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::Anthropic)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn claude_dashboard_snapshot_json(report_json: &str) -> Result<String, DashboardSnapshotJsonError> {
    let report = claude_provider_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::Claude)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn cursor_plan_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = cursor_plan_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::CursorPlan)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn cursor_platform_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = cursor_platform_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::CursorPlatform)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn openrouter_plan_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = openrouter_plan_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::OpenRouterPlan)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn openrouter_platform_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = openrouter_platform_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::OpenRouter)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn gemini_api_platform_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = gemini_api_platform_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::GeminiApi)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn deepseek_platform_dashboard_snapshot_json(
    report_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let report = deepseek_platform_snapshot_from_report_json(report_json)
        .map_err(DashboardSnapshotJsonError::DeepSeek)?;

    dashboard_json(report.generated_at, vec![report.provider_snapshot])
}

fn merge_dashboard_snapshots_json(
    snapshots_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let snapshots: Vec<DashboardSnapshot> =
        serde_json::from_str(snapshots_json).map_err(DashboardSnapshotJsonError::Deserialize)?;
    let generated_at = snapshots
        .iter()
        .map(|snapshot| &snapshot.generated_at)
        .max()
        .cloned()
        .ok_or(DashboardSnapshotJsonError::EmptySnapshots)?;
    let accounts = snapshots
        .into_iter()
        .flat_map(|snapshot| snapshot.accounts)
        .collect();

    dashboard_json(generated_at, accounts)
}

fn apply_alert_settings_json(request_json: &str) -> Result<String, DashboardSnapshotJsonError> {
    let value: serde_json::Value =
        serde_json::from_str(request_json).map_err(DashboardSnapshotJsonError::AlertSettings)?;
    let snapshot: DashboardSnapshot = serde_json::from_value(
        value
            .get("snapshot")
            .cloned()
            .unwrap_or(serde_json::Value::Null),
    )
    .map_err(DashboardSnapshotJsonError::AlertSettings)?;
    let settings: AlertSettings = match value.get("settings") {
        Some(settings) => serde_json::from_value(settings.clone())
            .map_err(DashboardSnapshotJsonError::AlertSettings)?,
        None => AlertSettings::default(),
    };
    let snapshot = apply_alert_settings_with_eligibility(snapshot, &settings, |account| {
        let capabilities = match account.source.origin() {
            SourceOrigin::Connection(id) => connection_capabilities(id),
            SourceOrigin::Mock => Some(mock_capabilities()),
            SourceOrigin::Unresolved => return None,
        };
        Some(
            capabilities.map_or_else(ThresholdEligibility::default, |capabilities| {
                ThresholdEligibility {
                    periods: capabilities.budget_periods,
                    plan: capabilities.plan_allowance_ids,
                    purchased: capabilities.purchased_allowance_ids,
                }
            }),
        )
    });
    serde_json::to_string(&snapshot).map_err(DashboardSnapshotJsonError::Serialize)
}

/// Windows the phone should remember as spent, from a snapshot it just loaded.
fn exhausted_windows_json(snapshot_json: &str) -> Result<String, DashboardSnapshotJsonError> {
    let snapshot: DashboardSnapshot =
        serde_json::from_str(snapshot_json).map_err(DashboardSnapshotJsonError::PlanRecovery)?;
    serde_json::to_string(&exhausted_windows(&snapshot))
        .map_err(DashboardSnapshotJsonError::Serialize)
}

/// Windows from `exhausted` that the snapshot reports usable again.
///
/// Both halves arrive in one object, as alert settings do: the shared string
/// transform takes a single argument.
fn plan_recoveries_json(request_json: &str) -> Result<String, DashboardSnapshotJsonError> {
    let value: serde_json::Value =
        serde_json::from_str(request_json).map_err(DashboardSnapshotJsonError::PlanRecovery)?;
    let snapshot: DashboardSnapshot = serde_json::from_value(
        value
            .get("snapshot")
            .cloned()
            .unwrap_or(serde_json::Value::Null),
    )
    .map_err(DashboardSnapshotJsonError::PlanRecovery)?;
    let exhausted: Vec<WindowKey> = match value.get("exhausted") {
        Some(exhausted) => serde_json::from_value(exhausted.clone())
            .map_err(DashboardSnapshotJsonError::PlanRecovery)?,
        None => Vec::new(),
    };
    serde_json::to_string(&plan_recoveries(&exhausted, &snapshot))
        .map_err(DashboardSnapshotJsonError::Serialize)
}

fn reconcile_plan_recoveries_json(
    request_json: &str,
) -> Result<String, DashboardSnapshotJsonError> {
    let value: serde_json::Value =
        serde_json::from_str(request_json).map_err(DashboardSnapshotJsonError::PlanRecovery)?;
    let snapshot: DashboardSnapshot = serde_json::from_value(
        value
            .get("snapshot")
            .cloned()
            .unwrap_or(serde_json::Value::Null),
    )
    .map_err(DashboardSnapshotJsonError::PlanRecovery)?;
    let pending: Vec<PendingRecovery> = serde_json::from_value(
        value
            .get("pending")
            .cloned()
            .unwrap_or(serde_json::Value::Null),
    )
    .map_err(DashboardSnapshotJsonError::PlanRecovery)?;
    serde_json::to_string(&reconcile_plan_recoveries(&snapshot, &pending))
        .map_err(DashboardSnapshotJsonError::Serialize)
}

/// Source capabilities and automatic polling declarations, keyed by storage key.
fn budget_declarations_json() -> Result<String, DashboardSnapshotJsonError> {
    let declaration = |capabilities| {
        serde_json::to_value(capabilities).map_err(DashboardSnapshotJsonError::Serialize)
    };
    let mut declarations = serde_json::Map::new();
    for id in ProviderConnectionId::ALL {
        let Some(capabilities) = connection_capabilities(id) else {
            continue;
        };
        let mut entry = declaration(capabilities)?;
        if let Some(guidance) = ward_pulse_providers::poll::guidance(id) {
            entry["automaticPollMinimumSeconds"] = guidance.min_interval.as_secs().into();
        }
        declarations.insert(id.storage_key().to_string(), entry);
    }
    declarations.insert(
        connection::MOCK_PLAN.to_string(),
        declaration(mock_capabilities())?,
    );
    serde_json::to_string(&declarations).map_err(DashboardSnapshotJsonError::Serialize)
}

fn snapshot_result_json(result: Result<String, DashboardSnapshotJsonError>) -> Option<String> {
    result_json("dashboardJson", result)
}

/// The result envelope every entry point returns, named by what it carries.
fn result_json(
    payload_key: &str,
    result: Result<String, DashboardSnapshotJsonError>,
) -> Option<String> {
    let envelope = match result {
        Ok(payload) => serde_json::json!({
            "status": "success",
            payload_key: payload,
        }),
        Err(error) => serde_json::json!({
            "status": "error",
            "message": error.to_string(),
        }),
    };
    serde_json::to_string(&envelope).ok()
}

/// Returns each adapter's capabilities, budget periods and optional automatic floor as
/// `budgetDeclarationsJson` in the result envelope.
#[no_mangle]
pub extern "C" fn ward_pulse_budget_declarations_result_json() -> *mut c_char {
    payload_json_into_raw("budgetDeclarationsJson", budget_declarations_json)
}

/// Builds the bundled mock dashboard and returns a JSON result envelope.
#[no_mangle]
pub extern "C" fn ward_pulse_dashboard_snapshot_result_json() -> *mut c_char {
    result_json_into_raw(dashboard_snapshot_json)
}

/// Builds a seeded multi-provider debug dashboard for the phone Mock data toggle
/// and returns a JSON result envelope.
#[no_mangle]
pub extern "C" fn ward_pulse_debug_dashboard_snapshot_result_json(seed: u64) -> *mut c_char {
    result_json_into_raw(move || debug_dashboard_snapshot_json(seed))
}

/// Builds a seeded debug dashboard at an explicit `YYYY-MM-DDTHH:MM:SSZ` UTC anchor.
/// Invalid dates return an error envelope, never an undated fallback. Free every
/// non-null result with [`ward_pulse_string_free`]; the caller retains the input.
/// The original seed-only entry point and its output are unchanged.
///
/// # Safety
///
/// Non-null `capture_anchor` must point to a valid null-terminated byte string.
/// Null and non-UTF-8 inputs return null.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_debug_dashboard_snapshot_at_result_json(
    seed: u64,
    capture_anchor: *const c_char,
) -> *mut c_char {
    transform_report_json(capture_anchor, |anchor| {
        snapshot_result_json(
            debug_multi_provider_dashboard_json_at(seed, Some(anchor))
                .map_err(DashboardSnapshotJsonError::DebugDemo),
        )
    })
}

/// Builds the seeded public Demo sample at a required `YYYY-MM-DDTHH:MM:SSZ` UTC
/// anchor. It includes Cursor Team and never the paused Claude plan source.
/// Invalid dates return an error envelope. Free every non-null result with
/// [`ward_pulse_string_free`]; the caller retains the input.
///
/// # Safety
///
/// Non-null `capture_anchor` must point to a valid null-terminated byte string.
/// Null and non-UTF-8 inputs return null.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_demo_dashboard_snapshot_at_result_json(
    seed: u64,
    capture_anchor: *const c_char,
) -> *mut c_char {
    transform_report_json(capture_anchor, |anchor| {
        snapshot_result_json(
            product_demo_dashboard_json_at(seed, anchor)
                .map_err(DashboardSnapshotJsonError::DebugDemo),
        )
    })
}

/// Wraps a snapshot build in the shared result envelope and hands the string
/// to the caller, who releases it with [`ward_pulse_string_free`].
fn result_json_into_raw(
    build: impl FnOnce() -> Result<String, DashboardSnapshotJsonError> + std::panic::UnwindSafe,
) -> *mut c_char {
    payload_json_into_raw("dashboardJson", build)
}

/// [`result_json_into_raw`] for a payload named other than `dashboardJson`.
fn payload_json_into_raw(
    payload_key: &str,
    build: impl FnOnce() -> Result<String, DashboardSnapshotJsonError> + std::panic::UnwindSafe,
) -> *mut c_char {
    match std::panic::catch_unwind(|| {
        result_json(payload_key, build()).and_then(|result| CString::new(result).ok())
    }) {
        Ok(Some(result)) => result.into_raw(),
        Ok(None) | Err(_) => ptr::null_mut(),
    }
}

/// Normalizes OpenAI reporting pages and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_openai_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(openai_dashboard_snapshot_json(json))
    })
}

/// Normalizes a sanitized Codex account report and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_codex_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(codex_dashboard_snapshot_json(json))
    })
}

/// Normalizes Anthropic Admin reporting pages and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_anthropic_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(anthropic_dashboard_snapshot_json(json))
    })
}

/// Normalizes a Claude oauth usage report and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_claude_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(claude_dashboard_snapshot_json(json))
    })
}

/// Normalizes a Cursor plan usage summary and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_cursor_plan_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(cursor_plan_dashboard_snapshot_json(json))
    })
}

/// Normalizes Cursor team Admin reporting pages and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_cursor_platform_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(cursor_platform_dashboard_snapshot_json(json))
    })
}

/// Normalizes an OpenRouter current-key report and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_openrouter_plan_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(openrouter_plan_dashboard_snapshot_json(json))
    })
}

/// Normalizes scoped OpenRouter workspace activity and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_openrouter_platform_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(openrouter_platform_dashboard_snapshot_json(json))
    })
}

/// Normalizes scoped Gemini API Monitoring pages and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_gemini_api_platform_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(gemini_api_platform_dashboard_snapshot_json(json))
    })
}

/// Normalizes an account-wide prepaid wallet report and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_deepseek_platform_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(deepseek_platform_dashboard_snapshot_json(json))
    })
}

/// Normalizes an account-bound Google Plan observation and returns a JSON result envelope.
///
/// # Safety
///
/// `report_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_google_plan_dashboard_snapshot_result_json(
    report_json: *const c_char,
) -> *mut c_char {
    transform_report_json(report_json, |json| {
        snapshot_result_json(
            google_plan_snapshot_from_report_json(json)
                .map_err(DashboardSnapshotJsonError::GooglePlan)
                .and_then(|report| {
                    dashboard_json(report.generated_at, vec![report.provider_snapshot])
                }),
        )
    })
}

/// Lists the plan windows a snapshot reports as spent, for the phone to keep
/// until its next poll, and returns a JSON result envelope.
///
/// # Safety
///
/// `snapshot_json` must be a non-null pointer to a valid, null-terminated UTF-8
/// string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_exhausted_windows_result_json(
    snapshot_json: *const c_char,
) -> *mut c_char {
    transform_report_json(snapshot_json, |json| {
        result_json("windowsJson", exhausted_windows_json(json))
    })
}

/// Reports which remembered windows have room again and returns a JSON result
/// envelope. The request carries `snapshot` and `exhausted` in one object.
///
/// # Safety
///
/// `request_json` must be a non-null pointer to a valid, null-terminated UTF-8
/// string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_plan_recoveries_result_json(
    request_json: *const c_char,
) -> *mut c_char {
    transform_report_json(request_json, |json| {
        result_json("recoveriesJson", plan_recoveries_json(json))
    })
}

/// Reconciles pending Plan targets and returns `reconciliationJson` in the result envelope.
///
/// # Safety
///
/// `request_json` must be a non-null pointer to a valid, null-terminated UTF-8 string.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_reconcile_plan_recoveries_result_json(
    request_json: *const c_char,
) -> *mut c_char {
    transform_report_json(request_json, |json| {
        result_json("reconciliationJson", reconcile_plan_recoveries_json(json))
    })
}

unsafe fn transform_report_json(
    report_json: *const c_char,
    transform: impl FnOnce(&str) -> Option<String> + std::panic::UnwindSafe,
) -> *mut c_char {
    if report_json.is_null() {
        return ptr::null_mut();
    }

    match std::panic::catch_unwind(|| {
        let report_json = unsafe { CStr::from_ptr(report_json) }.to_str().ok()?;
        transform(report_json).and_then(|result| CString::new(result).ok())
    }) {
        Ok(Some(result)) => result.into_raw(),
        Ok(None) | Err(_) => ptr::null_mut(),
    }
}

/// Merges normalized dashboard snapshots and returns a JSON result envelope.
///
/// # Safety
///
/// `snapshots_json` must be a non-null pointer to a valid, null-terminated UTF-8 JSON array.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_merge_dashboard_snapshots_result_json(
    snapshots_json: *const c_char,
) -> *mut c_char {
    transform_report_json(snapshots_json, |json| {
        snapshot_result_json(merge_dashboard_snapshots_json(json))
    })
}

/// Applies user alert threshold settings to a dashboard snapshot JSON.
///
/// Request body: `{ "snapshot": <DashboardSnapshot>, "settings": <AlertSettings> }`.
///
/// # Safety
///
/// `request_json` must be a non-null pointer to a valid, null-terminated UTF-8 JSON object.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_apply_alert_settings_result_json(
    request_json: *const c_char,
) -> *mut c_char {
    transform_report_json(request_json, |json| {
        snapshot_result_json(apply_alert_settings_json(json))
    })
}

/// Releases a string returned by a WardPulse dashboard snapshot function.
///
/// # Safety
///
/// `value` must be null or a pointer returned by
/// a WardPulse dashboard snapshot function that has not already been released.
#[no_mangle]
pub unsafe extern "C" fn ward_pulse_string_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

#[cfg(test)]
mod tests {
    use std::ffi::{CStr, CString};

    use super::*;

    #[test]
    fn source_c_api_round_trips_preserve_order_and_private_ownership() {
        use serde_json::{json, Value};
        use ward_pulse_core::model::{ProviderConnectionId, SourceOrigin};

        type Normalizer = unsafe extern "C" fn(*const c_char) -> *mut c_char;
        let cases: [(ProviderConnectionId, &str, &str, Normalizer, Value); 12] = [
            (
                ProviderConnectionId::OpenAiPlan,
                "codex",
                "codex-local",
                ward_pulse_codex_dashboard_snapshot_result_json,
                serde_json::from_str(include_str!(
                    "../../../fixtures/providers/codex/report.json"
                ))
                .unwrap(),
            ),
            (
                ProviderConnectionId::OpenAiPlatform,
                "openai",
                "openai-local",
                ward_pulse_openai_dashboard_snapshot_result_json,
                json!({
                    "accountId": "openai-local", "generatedAt": "2026-07-19T12:00:00Z",
                    "todayStart": 1_784_419_200_i64, "weekStart": 1_783_900_800_i64, "monthStart": 1_782_864_000_i64,
                    "usagePages": [include_str!("../../../fixtures/providers/openai/usage_completions.json")],
                    "costPages": [include_str!("../../../fixtures/providers/openai/costs.json")]
                }),
            ),
            (
                ProviderConnectionId::AnthropicPlan,
                "claude",
                "claude-local",
                ward_pulse_claude_dashboard_snapshot_result_json,
                serde_json::from_str(include_str!(
                    "../../../fixtures/providers/claude/oauth_usage.json"
                ))
                .unwrap(),
            ),
            (
                ProviderConnectionId::AnthropicPlatform,
                "claude",
                "anthropic-local",
                ward_pulse_anthropic_dashboard_snapshot_result_json,
                json!({
                    "accountId": "anthropic-local", "generatedAt": "2026-07-19T12:00:00Z", "capturedEndMicros": 1_784_462_400_000_000_i64,
                    "todayStart": "2026-07-19T00:00:00Z", "weekStart": "2026-07-13T00:00:00Z", "monthStart": "2026-07-01T00:00:00Z",
                    "usagePages": [include_str!("../../../fixtures/providers/claude/usage_report.json")],
                    "costPages": [include_str!("../../../fixtures/providers/claude/cost_report.json")]
                }),
            ),
            (
                ProviderConnectionId::CursorPlan,
                "cursor",
                "cursor-local",
                ward_pulse_cursor_plan_dashboard_snapshot_result_json,
                serde_json::from_str(include_str!(
                    "../../../fixtures/providers/cursor/usage_summary.json"
                ))
                .unwrap(),
            ),
            (
                ProviderConnectionId::CursorPlatform,
                "cursor",
                "cursor-team-local",
                ward_pulse_cursor_platform_dashboard_snapshot_result_json,
                json!({
                    "accountId": "cursor-team-local", "generatedAt": "2026-07-19T12:00:00Z",
                    "requestStartMs": 1_782_864_000_000_i64, "endExclusiveMs": 1_784_462_400_000_i64,
                    "todayStartMs": 1_784_419_200_000_i64, "weekStartMs": 1_783_900_800_000_i64, "monthStartMs": 1_782_864_000_000_i64,
                    "dailyUsagePages": [include_str!("../../../fixtures/providers/cursor/daily_usage.json")],
                    "billingItemPages": [include_str!("../../../fixtures/providers/cursor/billing_items.json")]
                }),
            ),
            (
                ProviderConnectionId::OpenRouterPlan,
                "openrouter",
                "openrouter-plan-local",
                ward_pulse_openrouter_plan_dashboard_snapshot_result_json,
                json!({
                    "accountId": "openrouter-plan-local",
                    "requestedAtMicros": 1_709_251_200_000_000_i64,
                    "retrievedAtMicros": 1_709_251_200_123_456_i64,
                    "keyJson": json!({"data": {"free_model_daily_requests": {
                        "used": 53, "limit": 50, "remaining": 0
                    }}}).to_string(),
                }),
            ),
            (
                ProviderConnectionId::OpenRouterPlatform,
                "openrouter",
                "openrouter-local",
                ward_pulse_openrouter_platform_dashboard_snapshot_result_json,
                json!({
                    "accountId": "openrouter-local",
                    "workspaceId": "workspace-example",
                    "requestedAtMicros": 1_709_251_200_000_000_i64,
                    "retrievedAtMicros": 1_709_251_200_123_456_i64,
                    "activityJson": include_str!("../../../fixtures/providers/openrouter/activity.json"),
                }),
            ),
            (
                ProviderConnectionId::GoogleGeminiAppsPlan,
                "google",
                "google.gemini-apps.plan",
                ward_pulse_google_plan_dashboard_snapshot_result_json,
                serde_json::from_str(include_str!(
                    "../../../fixtures/providers/google/gemini_apps_allowance.json"
                ))
                .unwrap(),
            ),
            (
                ProviderConnectionId::GoogleAntigravityPlan,
                "google",
                "google.antigravity.plan",
                ward_pulse_google_plan_dashboard_snapshot_result_json,
                serde_json::from_str(include_str!(
                    "../../../fixtures/providers/google/antigravity_allowance.json"
                ))
                .unwrap(),
            ),
            (
                ProviderConnectionId::GoogleGeminiApiPlatform,
                "google",
                "google-project-local",
                ward_pulse_gemini_api_platform_dashboard_snapshot_result_json,
                json!({
                    "accountId": "google-project-local",
                    "projectId": "project-example",
                    "requestedAtMicros": 1_709_251_380_000_000_i64,
                    "retrievedAtMicros": 1_709_251_380_123_456_i64,
                    "pages": [
                        {"responseJson": include_str!("../../../fixtures/providers/google/gemini_monitoring_page_1.json")},
                        {
                            "pageToken": "synthetic-page-2",
                            "responseJson": include_str!("../../../fixtures/providers/google/gemini_monitoring_page_2.json"),
                        },
                    ],
                }),
            ),
            (
                ProviderConnectionId::DeepSeekPlatform,
                "deepseek",
                "deepseek-local",
                ward_pulse_deepseek_platform_dashboard_snapshot_result_json,
                json!({
                    "accountId": "deepseek-local",
                    "retrievedAtMicros": 1_709_251_200_123_456_i64,
                    "balanceJson": include_str!("../../../fixtures/providers/deepseek/balance_subcent.json"),
                }),
            ),
        ];
        let mut snapshots = Vec::new();
        let mut expected_accounts = Vec::new();
        for (id, tag, account_id, normalize, report) in cases {
            let request = CString::new(report.to_string()).unwrap();
            let pointer = unsafe { normalize(request.as_ptr()) };
            assert!(!pointer.is_null());
            let result: Value =
                serde_json::from_str(unsafe { CStr::from_ptr(pointer) }.to_str().unwrap()).unwrap();
            unsafe { ward_pulse_string_free(pointer) };
            assert_eq!(
                result
                    .as_object()
                    .unwrap()
                    .keys()
                    .map(String::as_str)
                    .collect::<Vec<_>>(),
                ["dashboardJson", "status"]
            );
            assert_eq!(result["status"], "success");
            let mut snapshot: Value =
                serde_json::from_str(result["dashboardJson"].as_str().unwrap()).unwrap();
            let golden = match id {
                ProviderConnectionId::OpenRouterPlatform => Some(include_str!(
                    "../../../fixtures/snapshots/dashboard_openrouter.json"
                )),
                ProviderConnectionId::DeepSeekPlatform => Some(include_str!(
                    "../../../fixtures/snapshots/dashboard_deepseek.json"
                )),
                _ => None,
            };
            if let Some(golden) = golden {
                let expected: Value = serde_json::from_str(golden).unwrap();
                assert_eq!(snapshot, expected);
            }
            let account = &mut snapshot["accounts"][0];
            assert_eq!(account["accountId"], account_id);
            assert_eq!(account["provider"], tag);
            assert_eq!(account["connection"], id.storage_key());
            let expected_allowances: &[&str] = match id {
                ProviderConnectionId::OpenAiPlan => &["codex-primary", "codex-purchased-credits"],
                ProviderConnectionId::AnthropicPlan => &[
                    "claude-five-hour",
                    "claude-seven-day",
                    "claude-seven-day-opus",
                    "claude-extra-usage",
                ],
                ProviderConnectionId::CursorPlan => &[
                    "cursor-plan-models",
                    "cursor-plan-other",
                    "cursor-on-demand",
                ],
                ProviderConnectionId::OpenRouterPlan => &["free-model-daily-requests"],
                ProviderConnectionId::GoogleGeminiAppsPlan => &["five-hour", "weekly"],
                ProviderConnectionId::GoogleAntigravityPlan => &["weekly"],
                _ => &[],
            };
            let allowances = account
                .get("allowances")
                .and_then(Value::as_array)
                .into_iter()
                .flatten()
                .map(|allowance| allowance["id"].as_str().unwrap())
                .collect::<Vec<_>>();
            assert_eq!(allowances, expected_allowances, "{}", id.storage_key());
            // Only a completed-days source carries its exclusive coverage end.
            assert_eq!(
                account.get("budgetCoverageEndExclusive"),
                (id == ProviderConnectionId::AnthropicPlatform)
                    .then_some(&json!("2026-07-19T00:00:00Z")),
                "{}",
                id.storage_key()
            );
            // Shell-bound ownership must survive normalization's serialized boundary,
            // core reparsing and merge without granting sibling access.
            account["historyOwner"] = json!({"connection": id.storage_key(), "identity": format!("owner-{}", id.storage_key())});
            expected_accounts.push(account.clone());
            let parsed: DashboardSnapshot = serde_json::from_value(snapshot.clone()).unwrap();
            assert_eq!(
                parsed.accounts[0].source.origin(),
                SourceOrigin::Connection(id)
            );
            assert_eq!(serde_json::to_value(parsed).unwrap(), snapshot);
            snapshots.push(snapshot);
        }
        let request = CString::new(serde_json::to_string(&snapshots).unwrap()).unwrap();
        let pointer = unsafe { ward_pulse_merge_dashboard_snapshots_result_json(request.as_ptr()) };
        assert!(!pointer.is_null());
        let result: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(pointer) }.to_str().unwrap()).unwrap();
        unsafe { ward_pulse_string_free(pointer) };
        assert_eq!(result["status"], "success");
        let merged: Value =
            serde_json::from_str(result["dashboardJson"].as_str().unwrap()).unwrap();
        assert_eq!(merged["accounts"], json!(expected_accounts));
        let reparsed: DashboardSnapshot = serde_json::from_value(merged.clone()).unwrap();
        assert_eq!(reparsed.accounts.len(), snapshots.len());
        assert_eq!(serde_json::to_value(reparsed).unwrap(), merged);
    }

    #[test]
    fn snapshot_json_matches_golden_fixture() {
        let actual: serde_json::Value =
            serde_json::from_str(&dashboard_snapshot_json().expect("serialize dashboard snapshot"))
                .expect("parse dashboard snapshot JSON");
        let expected: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/snapshots/dashboard_today.json"
        ))
        .expect("parse golden dashboard snapshot");

        assert_eq!(actual, expected);
        let legacy: DashboardSnapshot = serde_json::from_value(expected).unwrap();
        assert!(legacy.alert_conditions.is_empty());
        assert!(serde_json::to_value(legacy)
            .unwrap()
            .get("alertConditions")
            .is_none());
    }

    /// Real budget and snapshot production for USD 0.04 spent of USD 100.00:
    /// 0.04% used, which the phone must not publish to Wear as zero.
    ///
    /// With `WARDPULSE_WATCH_WITNESS_DIR` set, the produced bytes are first
    /// written to a new file there for the phone regression to read.
    #[test]
    fn fractional_watch_snapshot_matches_fixture() {
        use ward_pulse_core::budget::calculate_budget_state;
        use ward_pulse_core::model::{BudgetPeriod, Money, ProviderConnectionId, ProviderSource};

        let generated_at = DateTimeUtc::new("2026-06-27T18:42:00Z");
        let usd = |minor_units| Some(Money::minor_units(minor_units, "USD"));
        let today = calculate_budget_state(BudgetPeriod::Today, usd(4), usd(10_000), None);
        let account = ProviderSnapshot {
            account_id: "openai-platform-local".to_owned(),
            source: ProviderSource::connection(ProviderConnectionId::OpenAiPlatform),
            history_owner: None,
            status: today.status,
            today,
            week: calculate_budget_state(BudgetPeriod::Week, None, None, None),
            month: calculate_budget_state(BudgetPeriod::Month, None, None, None),
            api_funds_available: None,
            credits: Vec::new(),
            allowances: Vec::new(),
            buckets: Vec::new(),
            model_breakdown: Vec::new(),
            last_successful_sync_at: Some(generated_at.clone()),
            last_error: None,
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
        };
        let produced = dashboard_json(generated_at, vec![account]).expect("serialize snapshot");

        if let Some(dir) = std::env::var_os("WARDPULSE_WATCH_WITNESS_DIR") {
            use std::io::Write;
            // `create_new` refuses a file left by an earlier run.
            std::fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(std::path::PathBuf::from(dir).join("dashboard_watch_fractional.json"))
                .and_then(|mut file| file.write_all(produced.as_bytes()))
                .expect("export a fresh producer witness");
        }

        let actual: serde_json::Value =
            serde_json::from_str(&produced).expect("parse produced snapshot");
        let expected: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/snapshots/dashboard_watch_fractional.json"
        ))
        .expect("parse fractional snapshot fixture");
        assert_eq!(actual, expected);
        assert_eq!(actual["accounts"][0]["today"]["usedPercent"], 0.04);
    }

    /// The golden both sides read: this crate builds it, and the phone parses
    /// the same file. A drift here is a contract break, not a test detail.
    #[test]
    fn plan_recoveries_match_the_golden_fixture() {
        let golden: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/snapshots/plan_recovery.json"
        ))
        .expect("parse golden plan recovery");

        let spent = snapshot_with_weekly_percent(100.0);
        let windows: serde_json::Value =
            serde_json::from_str(&exhausted_windows_json(&spent).expect("list exhausted windows"))
                .expect("parse exhausted windows");
        assert_eq!(windows, golden["exhausted"]);

        let request = serde_json::json!({
            "snapshot": serde_json::from_str::<serde_json::Value>(&snapshot_with_weekly_percent(
                4.0,
            ))
            .expect("parse snapshot"),
            "exhausted": golden["exhausted"],
        });
        let recoveries: serde_json::Value = serde_json::from_str(
            &plan_recoveries_json(&request.to_string()).expect("list recoveries"),
        )
        .expect("parse recoveries");

        assert_eq!(recoveries, golden["recoveries"]);
    }

    #[test]
    fn plan_recovery_ffi_respects_source_and_history_owner() {
        use serde_json::{json, Value};

        fn call(
            entry: unsafe extern "C" fn(*const c_char) -> *mut c_char,
            payload_key: &str,
            request: &Value,
        ) -> Value {
            let request = CString::new(request.to_string()).unwrap();
            let pointer = unsafe { entry(request.as_ptr()) };
            assert!(!pointer.is_null());
            let envelope =
                serde_json::from_slice::<Value>(unsafe { CStr::from_ptr(pointer) }.to_bytes());
            unsafe { ward_pulse_string_free(pointer) };
            let envelope = envelope.unwrap();
            assert_eq!(envelope["status"], "success");
            serde_json::from_str(envelope[payload_key].as_str().unwrap()).unwrap()
        }

        let gemini = "google.gemini-apps.plan";
        for (provider, connection, owner_connection, eligible) in [
            ("codex", gemini, None, false),
            ("codex", gemini, Some(gemini), false),
            ("codex", "openai.plan", None, true),
            ("codex", "anthropic.plan", None, true),
            ("codex", "legacy.plan", None, true),
            ("google", gemini, None, false),
            ("google", gemini, Some("google.antigravity.plan"), false),
            ("google", gemini, Some(gemini), true),
        ] {
            let mut snapshot: Value =
                serde_json::from_str(&snapshot_with_weekly_percent(100.0)).unwrap();
            let account = &mut snapshot["accounts"][0];
            account["accountId"] = json!("local-plan");
            account["provider"] = json!(provider);
            account["connection"] = json!(connection);
            let allowances = account["allowances"].as_array_mut().unwrap();
            allowances.truncate(1);
            allowances[0]["id"] = json!("weekly");
            allowances[0]["recoveryRequirements"]["allowanceIds"] = json!(["weekly"]);

            let mut key = json!({"accountId": "local-plan", "allowanceId": "weekly"});
            if let Some(owner_connection) = owner_connection {
                let owner = json!({"connection": owner_connection, "identity": "a".repeat(64)});
                account["historyOwner"] = owner.clone();
                key["historyOwner"] = owner;
            }
            let windows = call(
                ward_pulse_exhausted_windows_result_json,
                "windowsJson",
                &snapshot,
            );
            let context = format!("{provider}/{connection}, owner {owner_connection:?}");
            let expected_windows = if eligible { json!([&key]) } else { json!([]) };
            assert_eq!(windows, expected_windows, "{context}");

            snapshot["accounts"][0]["allowances"][0]["usedPercent"] = json!(20.0);
            let recoveries = call(
                ward_pulse_plan_recoveries_result_json,
                "recoveriesJson",
                &json!({"snapshot": snapshot, "exhausted": [key]}),
            );
            let recoveries = recoveries.as_array().unwrap();
            assert_eq!(recoveries.len(), usize::from(eligible), "{context}");
            if let Some(recovery) = recoveries.first() {
                assert_eq!(recovery["accountId"], "local-plan", "{context}");
                assert_eq!(recovery["allowanceId"], "weekly", "{context}");
                assert_eq!(recovery["provider"], provider, "{context}");
                assert_eq!(
                    recovery["historyOwner"]["connection"].as_str(),
                    owner_connection,
                    "{context}"
                );
            }
        }
    }

    #[test]
    fn reconciliation_envelope_preserves_requirements_through_merge_and_settings() {
        let normalized = codex_dashboard_snapshot_json(include_str!(
            "../../../fixtures/providers/codex/recovery_report.json"
        ))
        .unwrap();
        let snapshot: serde_json::Value = serde_json::from_str(&normalized).unwrap();
        let merged =
            merge_dashboard_snapshots_json(&serde_json::json!([snapshot]).to_string()).unwrap();
        let applied = apply_alert_settings_json(&serde_json::json!({
            "snapshot": serde_json::from_str::<serde_json::Value>(&merged).unwrap(), "settings": {}
        }).to_string()).unwrap();
        let request = serde_json::json!({"snapshot": serde_json::from_str::<serde_json::Value>(&applied).unwrap(), "pending": []});
        let encoded = result_json(
            "reconciliationJson",
            reconcile_plan_recoveries_json(&request.to_string()),
        )
        .unwrap();
        let envelope: serde_json::Value = serde_json::from_str(&encoded).unwrap();
        let result: serde_json::Value =
            serde_json::from_str(envelope["reconciliationJson"].as_str().unwrap()).unwrap();
        assert_eq!(result["pending"][0]["accountId"], "codex-local");
        assert_eq!(result["pending"][0]["requirements"]["complete"], true);
        assert_eq!(
            result["pending"][0]["requirements"]["allowanceIds"],
            serde_json::json!(["codex-primary", "codex-secondary"])
        );
        assert!(result["recoveries"].as_array().unwrap().is_empty());
    }

    #[test]
    fn a_recovery_request_without_remembered_windows_is_empty() {
        let request = serde_json::json!({
            "snapshot": serde_json::from_str::<serde_json::Value>(&snapshot_with_weekly_percent(
                4.0,
            ))
            .expect("parse snapshot"),
        });

        let recoveries = plan_recoveries_json(&request.to_string()).expect("list recoveries");

        assert_eq!(recoveries, "[]");
    }

    #[test]
    fn normalized_json_transforms_preserve_private_history_owners() {
        let owner = serde_json::json!({
            "connection": "anthropic.plan",
            "identity": "a".repeat(64),
        });
        let mut snapshot = bound_claude_snapshot(100.0);
        snapshot["accounts"][0]["historyOwner"] = owner.clone();
        let merged: serde_json::Value = serde_json::from_str(
            &merge_dashboard_snapshots_json(&serde_json::json!([snapshot]).to_string()).unwrap(),
        )
        .unwrap();
        assert_eq!(merged["accounts"][0]["historyOwner"], owner);

        let request = serde_json::json!({
            "snapshot": merged,
            "settings": {"connections": {"anthropic.plan": {"plan": {"at": 80}}}},
        });
        let mut applied: serde_json::Value =
            serde_json::from_str(&apply_alert_settings_json(&request.to_string()).unwrap())
                .unwrap();
        assert_eq!(applied["accounts"][0]["historyOwner"], owner);
        assert_eq!(applied["alertConditions"].as_array().unwrap().len(), 2);
        for condition in applied["alertConditions"].as_array().unwrap() {
            assert_eq!(condition["key"]["historyOwner"], owner);
        }
        assert!(applied["watchSummary"].get("historyOwner").is_none());
        assert!(!applied["alerts"]
            .to_string()
            .contains(owner["identity"].as_str().unwrap()));

        let exhausted: serde_json::Value =
            serde_json::from_str(&exhausted_windows_json(&applied.to_string()).unwrap()).unwrap();
        assert_eq!(exhausted.as_array().unwrap().len(), 2);
        for key in exhausted.as_array().unwrap() {
            assert_eq!(key["historyOwner"], owner);
        }
        applied["accounts"][0]["allowances"][0]["usedPercent"] = serde_json::json!(20.0);
        let request = serde_json::json!({"snapshot": applied, "exhausted": exhausted});
        let recoveries: serde_json::Value =
            serde_json::from_str(&plan_recoveries_json(&request.to_string()).unwrap()).unwrap();
        assert!(recoveries.as_array().unwrap().is_empty());
        let mut usable = request;
        usable["snapshot"]["accounts"][0]["allowances"][1]["usedPercent"] = serde_json::json!(20.0);
        let recoveries: serde_json::Value =
            serde_json::from_str(&plan_recoveries_json(&usable.to_string()).unwrap()).unwrap();
        assert_eq!(recoveries.as_array().unwrap().len(), 2);
        for recovery in recoveries.as_array().unwrap() {
            assert_eq!(recovery["historyOwner"], owner);
        }
    }

    /// A one-account dashboard whose weekly window sits at `used_percent`.
    fn snapshot_with_weekly_percent(used_percent: f64) -> String {
        claude_snapshot(used_percent, ["claude-weekly", "claude-session"]).to_string()
    }

    fn bound_claude_snapshot(used_percent: f64) -> serde_json::Value {
        let mut snapshot = claude_snapshot(used_percent, ["claude-seven-day", "claude-five-hour"]);
        snapshot["accounts"][0]["connection"] = serde_json::json!("anthropic.plan");
        snapshot
    }

    fn claude_snapshot(used_percent: f64, [weekly, session]: [&str; 2]) -> serde_json::Value {
        let mut snapshot: serde_json::Value = serde_json::from_str(include_str!(
            "../../../fixtures/snapshots/dashboard_today.json"
        ))
        .expect("parse golden dashboard snapshot");
        snapshot["accounts"] = serde_json::json!([{
            "accountId": "claude-local",
            "provider": "claude",
            "status": "ok",
            "today": snapshot["todayTotal"],
            "week": snapshot["weekTotal"],
            "month": snapshot["monthTotal"],
            "credits": [],
            "allowances": [
                {
                    "id": weekly,
                    "recoveryRequirements": {"allowanceIds":[weekly,session],"complete":true},
                    "source": "plan",
                    "label": "Weekly plan",
                    "usedPercent": used_percent,
                    "used": null,
                    "limit": null,
                    "remaining": null,
                    "windowMinutes": null,
                    "resetsAt": "2026-08-17T09:00:00Z",
                    "status": "ok"
                },
                {
                    "id": session,
                    "recoveryRequirements": {"allowanceIds":[session,weekly],"complete":true},
                    "source": "plan",
                    "label": "5-hour session",
                    "usedPercent": 100.0,
                    "used": null,
                    "limit": null,
                    "remaining": null,
                    "windowMinutes": 300,
                    "resetsAt": "2026-08-17T09:00:00Z",
                    "status": "warning"
                }
            ],
            "buckets": [],
            "modelBreakdown": [],
            "lastSuccessfulSyncAt": null,
            "lastError": null
        }]);
        snapshot
    }

    #[test]
    fn debug_dashboard_includes_all_providers() {
        let json = debug_dashboard_snapshot_json(99).expect("debug dashboard");
        let snapshot: serde_json::Value =
            serde_json::from_str(&json).expect("parse debug dashboard");
        let providers: Vec<&str> = snapshot["accounts"]
            .as_array()
            .expect("accounts")
            .iter()
            .filter_map(|account| account["provider"].as_str())
            .collect();
        assert!(providers.contains(&"openai"));
        assert!(providers.contains(&"codex"));
        assert!(providers.contains(&"claude"));
        assert!(providers.contains(&"cursor"));
        assert!(!providers.contains(&"mock"));
    }

    #[test]
    fn dated_debug_api_owns_results_but_borrows_its_anchor() {
        for (anchor, status) in [
            ("2026-11-02T12:00:00Z", "success"),
            ("2026-02-30T12:00:00Z", "error"),
            ("", "error"),
        ] {
            let request = CString::new(anchor).unwrap();
            let result =
                unsafe { ward_pulse_debug_dashboard_snapshot_at_result_json(7, request.as_ptr()) };
            assert!(!result.is_null());
            let envelope: serde_json::Value =
                serde_json::from_str(unsafe { CStr::from_ptr(result) }.to_str().unwrap()).unwrap();
            unsafe { ward_pulse_string_free(result) };
            assert_eq!(envelope["status"], status);
            assert_eq!(request.to_str().unwrap(), anchor);
            if status == "success" {
                let snapshot: serde_json::Value =
                    serde_json::from_str(envelope["dashboardJson"].as_str().unwrap()).unwrap();
                assert_eq!(snapshot["generatedAt"], anchor);
            } else {
                assert!(envelope["message"]
                    .as_str()
                    .unwrap()
                    .contains("capture anchor"));
                assert!(envelope.get("dashboardJson").is_none());
            }
        }
        let invalid_utf8 = CString::new(vec![0xff]).unwrap();
        for input in [ptr::null(), invalid_utf8.as_ptr()] {
            assert!(
                unsafe { ward_pulse_debug_dashboard_snapshot_at_result_json(7, input) }.is_null()
            );
        }
    }

    #[test]
    fn product_demo_api_matches_the_sample_and_borrows_its_anchor() {
        for (anchor, status) in [
            ("2026-11-02T12:00:00Z", "success"),
            ("2027-01-01T00:00:00Z", "success"),
            ("2026-02-30T12:00:00Z", "error"),
            ("", "error"),
        ] {
            let request = CString::new(anchor).unwrap();
            let result =
                unsafe { ward_pulse_demo_dashboard_snapshot_at_result_json(7, request.as_ptr()) };
            assert!(!result.is_null());
            let envelope: serde_json::Value =
                serde_json::from_str(unsafe { CStr::from_ptr(result) }.to_str().unwrap()).unwrap();
            unsafe { ward_pulse_string_free(result) };
            assert_eq!(envelope["status"], status);
            assert_eq!(request.to_str().unwrap(), anchor);
            if status == "success" {
                let json = envelope["dashboardJson"].as_str().unwrap();
                assert_eq!(json, product_demo_dashboard_json_at(7, anchor).unwrap());
                let snapshot: DashboardSnapshot = serde_json::from_str(json).unwrap();
                assert_eq!(snapshot.generated_at.as_str(), anchor);
                assert_eq!(
                    snapshot
                        .accounts
                        .iter()
                        .map(|account| account.source.explicit_connection().unwrap())
                        .collect::<Vec<_>>(),
                    [
                        "openai.platform",
                        "openai.plan",
                        "anthropic.platform",
                        "cursor.plan",
                        "cursor.platform",
                    ]
                );
                assert_eq!(
                    snapshot,
                    build_dashboard_snapshot(
                        snapshot.generated_at.clone(),
                        snapshot.accounts.clone()
                    )
                );
            } else {
                assert!(envelope["message"]
                    .as_str()
                    .unwrap()
                    .contains("capture anchor"));
                assert!(envelope.get("dashboardJson").is_none());
            }
        }
        let invalid_utf8 = CString::new(vec![0xff]).unwrap();
        for input in [ptr::null(), invalid_utf8.as_ptr()] {
            assert!(
                unsafe { ward_pulse_demo_dashboard_snapshot_at_result_json(7, input) }.is_null()
            );
        }
    }

    #[test]
    fn c_api_returns_owned_snapshot_envelope() {
        let value = ward_pulse_dashboard_snapshot_result_json();
        assert!(!value.is_null());

        let json = unsafe { CStr::from_ptr(value) }
            .to_str()
            .expect("dashboard envelope is UTF-8");
        let envelope: serde_json::Value =
            serde_json::from_str(json).expect("parse dashboard envelope JSON");
        assert_eq!(envelope["status"], "success");

        let snapshot: serde_json::Value =
            serde_json::from_str(envelope["dashboardJson"].as_str().expect("dashboard JSON"))
                .expect("parse dashboard snapshot JSON");
        assert_eq!(snapshot["accounts"][0]["accountId"], "mock-local");

        unsafe { ward_pulse_string_free(value) };
    }

    #[test]
    fn c_api_returns_owned_budget_declarations_envelope() {
        use serde_json::{json, Value};

        let pointer = ward_pulse_budget_declarations_result_json();
        assert!(!pointer.is_null());
        let envelope: Value =
            serde_json::from_str(unsafe { CStr::from_ptr(pointer) }.to_str().unwrap()).unwrap();
        unsafe { ward_pulse_string_free(pointer) };
        let declarations: Value =
            serde_json::from_str(envelope["budgetDeclarationsJson"].as_str().unwrap()).unwrap();
        assert_eq!(
            envelope,
            json!({"status": "success", "budgetDeclarationsJson": envelope["budgetDeclarationsJson"]})
        );
        let expected = [
            ("openai.plan", json!([]), "currentDay", Some(300)),
            (
                "openai.platform",
                json!(["today", "week", "month"]),
                "currentDay",
                Some(300),
            ),
            ("anthropic.plan", json!([]), "currentDay", Some(300)),
            (
                "anthropic.platform",
                json!(["week", "month"]),
                "completedDays",
                Some(60),
            ),
            ("cursor.plan", json!([]), "currentDay", Some(300)),
            (
                "cursor.platform",
                json!(["today", "week", "month"]),
                "currentDay",
                Some(300),
            ),
            ("openrouter.plan", json!([]), "currentDay", None),
            ("openrouter.platform", json!([]), "currentDay", Some(300)),
            ("google.gemini-apps.plan", json!([]), "currentDay", None),
            ("google.antigravity.plan", json!([]), "currentDay", None),
            ("google.gemini-api.platform", json!([]), "currentDay", None),
            ("deepseek.platform", json!([]), "currentDay", None),
            (
                "mock.plan",
                json!(["today", "week", "month"]),
                "currentDay",
                None,
            ),
        ];
        assert_eq!(declarations.as_object().unwrap().len(), expected.len());
        for (key, periods, coverage, floor) in expected {
            let entry = &declarations[key];
            assert_eq!(entry["periods"], periods, "{key}");
            assert_eq!(entry["spendCoverage"], coverage, "{key}");
            assert_eq!(
                entry["supportsDatedModelHistory"],
                key == "openrouter.platform",
                "{key}"
            );
            assert_eq!(
                entry
                    .get("automaticPollMinimumSeconds")
                    .and_then(Value::as_u64),
                floor,
                "{key}"
            );
        }
        assert_eq!(
            declarations["openai.plan"]["planAllowanceIds"],
            json!([{"suffix": "-primary"}, {"suffix": "-secondary"}])
        );
        let claude = &declarations["anthropic.plan"];
        assert_eq!(claude["supportsPlanAllowances"], true);
        assert_eq!(
            claude["purchasedAllowanceIds"],
            json!([{"exact": "claude-extra-usage"}])
        );
        assert_eq!(
            claude["purchasedAllowance"],
            json!({"kind": "monthlyUsage", "id": "claude-extra-usage", "label": "Extra usage"})
        );
        assert_eq!(
            claude["usageBuckets"],
            json!({"daily": false, "hourly": false})
        );
        assert_eq!(
            declarations["openrouter.platform"]["supportsUsageModelBreakdown"],
            false
        );
        let reporting = &declarations["anthropic.platform"];
        assert_eq!(reporting["supportsPlanAllowances"], false);
        assert_eq!(reporting["purchasedAllowance"], json!({"kind": "none"}));
        assert_eq!(reporting["supportsUsageModelBreakdown"], true);
        assert_eq!(reporting["supportsRequests"], false);
        for key in ["google.gemini-apps.plan", "google.antigravity.plan"] {
            assert_eq!(declarations[key]["supportsPlanAllowances"], true);
        }
        let counts = &declarations["openrouter.plan"];
        assert_eq!(
            counts["phoneDailyCountAllowanceId"],
            "free-model-daily-requests"
        );
        assert_eq!(counts["planAllowanceIds"], json!([]));
        assert_eq!(counts["supportsPlanAllowances"], false);
        let wallet = &declarations["deepseek.platform"];
        assert_eq!(wallet["supportsPrepaidWallet"], true);
        assert_eq!(wallet["purchasedAllowance"], json!({"kind": "none"}));
    }

    #[test]
    fn c_api_accepts_null_free() {
        unsafe { ward_pulse_string_free(ptr::null_mut()) };
    }

    #[test]
    fn result_api_normalizes_openai_report_json() {
        let usage = include_str!("../../../fixtures/providers/openai/usage_completions.json");
        let costs = include_str!("../../../fixtures/providers/openai/costs.json");
        let request = CString::new(
            serde_json::json!({
                "accountId": "openai-local",
                "generatedAt": "2026-07-19T12:00:00Z",
                "todayStart": 1_784_419_200_i64,
                "weekStart": 1_783_900_800_i64,
                "monthStart": 1_782_864_000_i64,
                "usagePages": [usage],
                "costPages": [costs]
            })
            .to_string(),
        )
        .expect("request has no null bytes");

        let value = unsafe { ward_pulse_openai_dashboard_snapshot_result_json(request.as_ptr()) };
        assert!(!value.is_null());

        let result: serde_json::Value = serde_json::from_str(
            unsafe { CStr::from_ptr(value) }
                .to_str()
                .expect("result is UTF-8"),
        )
        .expect("parse result JSON");
        assert_eq!(result["status"], "success");

        let snapshot: serde_json::Value =
            serde_json::from_str(result["dashboardJson"].as_str().expect("dashboard JSON"))
                .expect("parse dashboard JSON");
        assert_eq!(snapshot["accounts"][0]["provider"], "openai");
        assert_eq!(snapshot["todayTotal"]["spent"]["minorUnits"], 50);

        unsafe { ward_pulse_string_free(value) };
    }

    #[test]
    fn result_api_normalizes_codex_report_json() {
        for (generated_at, expected) in [
            ("2026-07-19T12:00:00Z", "2026-07-19T12:00:00Z"),
            ("2026-11-14T09:00:00.100Z", "2026-11-14T09:00:00.1Z"),
            ("2026-11-14T09:00:00.800Z", "2026-11-14T09:00:00.8Z"),
            ("2026-11-14T09:00:00.123456Z", "2026-11-14T09:00:00.123456Z"),
        ] {
            let mut report: serde_json::Value = serde_json::from_str(include_str!(
                "../../../fixtures/providers/codex/report.json"
            ))
            .expect("parse sanitized Codex report");
            report["generatedAt"] = generated_at.into();
            let request = CString::new(report.to_string()).expect("request has no null bytes");

            let value =
                unsafe { ward_pulse_codex_dashboard_snapshot_result_json(request.as_ptr()) };
            assert!(!value.is_null());

            let result: serde_json::Value = serde_json::from_str(
                unsafe { CStr::from_ptr(value) }
                    .to_str()
                    .expect("result is UTF-8"),
            )
            .expect("parse result JSON");
            unsafe { ward_pulse_string_free(value) };
            assert_eq!(result["status"], "success");

            let snapshot: serde_json::Value =
                serde_json::from_str(result["dashboardJson"].as_str().expect("dashboard JSON"))
                    .expect("parse dashboard JSON");
            assert_eq!(snapshot["accounts"][0]["provider"], "codex");
            assert_eq!(
                snapshot["accounts"][0]["allowances"][0]["usedPercent"],
                84.0
            );
            assert_eq!(snapshot["generatedAt"], expected);
            assert_eq!(snapshot["accounts"][0]["lastSuccessfulSyncAt"], expected);
        }
    }

    #[test]
    fn merge_selects_positive_fraction_after_its_whole_second() {
        let whole = "2026-11-14T09:00:00Z";
        let fraction = "2026-11-14T09:00:00.1Z";
        for times in [[whole, fraction], [fraction, whole]] {
            let snapshots = times.map(|time| build_dashboard_snapshot(time.into(), vec![]));
            let merged = merge_dashboard_snapshots_json(
                &serde_json::to_string(&snapshots).expect("serialize snapshots"),
            )
            .expect("merge snapshots");
            let snapshot: DashboardSnapshot =
                serde_json::from_str(&merged).expect("parse snapshot");
            assert_eq!(snapshot.generated_at.as_str(), fraction);
        }
    }

    #[test]
    fn result_api_merges_provider_snapshots() {
        let mock: serde_json::Value = serde_json::from_str(
            &dashboard_snapshot_json().expect("serialize mock dashboard snapshot"),
        )
        .expect("parse mock dashboard snapshot");
        let codex: serde_json::Value = serde_json::from_str(
            &codex_dashboard_snapshot_json(include_str!(
                "../../../fixtures/providers/codex/report.json"
            ))
            .expect("serialize Codex dashboard snapshot"),
        )
        .expect("parse Codex dashboard snapshot");
        let request = CString::new(serde_json::json!([mock, codex]).to_string())
            .expect("request has no null bytes");

        let value = unsafe { ward_pulse_merge_dashboard_snapshots_result_json(request.as_ptr()) };
        assert!(!value.is_null());
        let result: serde_json::Value = serde_json::from_str(
            unsafe { CStr::from_ptr(value) }
                .to_str()
                .expect("result is UTF-8"),
        )
        .expect("parse result JSON");
        let snapshot: serde_json::Value =
            serde_json::from_str(result["dashboardJson"].as_str().expect("dashboard JSON"))
                .expect("parse dashboard JSON");

        assert_eq!(snapshot["accounts"].as_array().unwrap().len(), 2);
        assert_eq!(snapshot["accounts"][0]["provider"], "mock");
        assert_eq!(snapshot["accounts"][1]["provider"], "codex");

        unsafe { ward_pulse_string_free(value) };
    }

    #[test]
    fn result_api_applies_alert_settings() {
        let snapshot: serde_json::Value = serde_json::from_str(
            &dashboard_snapshot_json().expect("serialize mock dashboard snapshot"),
        )
        .expect("parse mock dashboard snapshot");
        let request = CString::new(
            serde_json::json!({
                "snapshot": snapshot,
                "settings": {
                    "connections": {
                        "mock.plan": { "today": { "at": 20 } }
                    }
                }
            })
            .to_string(),
        )
        .expect("request has no null bytes");

        let value = unsafe { ward_pulse_apply_alert_settings_result_json(request.as_ptr()) };
        assert!(!value.is_null());
        let result: serde_json::Value = serde_json::from_str(
            unsafe { CStr::from_ptr(value) }
                .to_str()
                .expect("result is UTF-8"),
        )
        .expect("parse result JSON");
        assert_eq!(result["status"], "success");
        let applied: serde_json::Value =
            serde_json::from_str(result["dashboardJson"].as_str().expect("dashboard JSON"))
                .expect("parse dashboard JSON");
        let alerts = applied["alerts"].as_array().expect("alerts");
        assert_eq!(alerts.len(), 1);
        assert_eq!(alerts[0]["severity"], "warning");
        let condition = &applied["alertConditions"][0];
        assert_eq!(condition["state"], "crossed");
        assert_eq!(condition["alert"], alerts[0]);
        assert_eq!(
            condition["key"],
            serde_json::json!({
                "provider": "mock", "accountId": "mock-local", "connection": "mock.plan",
                "target": {"kind": "budget", "period": "today"}
            })
        );

        unsafe { ward_pulse_string_free(value) };
    }

    #[test]
    fn unresolved_legacy_alerts_keep_their_historical_route_and_targets() {
        let snapshot = claude_snapshot(80.0, ["claude-weekly", "claude-session"]);
        let applied: serde_json::Value = serde_json::from_str(
            &apply_alert_settings_json(
                &serde_json::json!({
                    "snapshot": snapshot,
                    "settings": {"connections": {"anthropic.plan": {
                        "planWindows": {"claude-weekly": {"at": 80}}
                    }}}
                })
                .to_string(),
            )
            .unwrap(),
        )
        .unwrap();
        assert!(applied["accounts"][0]["connection"].is_null());
        let conditions = applied["alertConditions"].as_array().unwrap();
        assert_eq!(conditions.len(), 1);
        assert_eq!(conditions[0]["state"], "crossed");
        assert_eq!(conditions[0]["key"]["connection"], "anthropic.plan");
        assert_eq!(conditions[0]["key"]["target"]["id"], "claude-weekly");
    }

    #[test]
    fn result_api_applies_sparse_overrides_to_declared_plan_windows_only() {
        let mut snapshot = bound_claude_snapshot(80.0);
        let account = &mut snapshot["accounts"][0];
        account["today"]["spent"] = serde_json::json!({"minorUnits": 50, "currency": "USD"});
        let raw_today = account["today"].clone();
        account["allowances"][1]["status"] = serde_json::json!("ok");
        let mut extra = account["allowances"][0].clone();
        extra["id"] = serde_json::json!("claude-extra-usage");
        extra["source"] = serde_json::json!("purchased");
        extra["label"] = serde_json::json!("Extra usage");
        let mut unknown = account["allowances"][0].clone();
        unknown["id"] = serde_json::json!("claude-seven-day-opus");
        unknown["usedPercent"] = serde_json::Value::Null;
        unknown["status"] = serde_json::json!("unknown");
        let mut zero = unknown.clone();
        zero["id"] = serde_json::json!("claude-seven-day-sonnet");
        zero["usedPercent"] = serde_json::json!(0.0);
        zero["status"] = serde_json::json!("ok");
        let mut undeclared = account["allowances"][0].clone();
        undeclared["id"] = serde_json::json!("undeclared-window");
        let mut wrong_kind = extra.clone();
        wrong_kind["id"] = serde_json::json!("claude-seven-day");
        account["allowances"]
            .as_array_mut()
            .unwrap()
            .extend([extra, unknown, zero, undeclared, wrong_kind]);

        for (rules, alert_count, statuses, condition_states) in [
            (
                serde_json::json!({
                    "plan": {"warnAt": 80}, "purchased": {"at": 80},
                    "today": {"at": 50}, "budget": {"today": 100}
                }),
                3,
                ["warning", "warning", "warning", "unknown", "ok", "ok", "ok"],
                vec!["crossed", "crossed", "crossed", "unknown", "clear"],
            ),
            (
                serde_json::json!({
                    "plan": {"at": 80},
                    "planWindows": {"claude-seven-day": {}, "claude-five-hour": {"at": 100}},
                    "purchased": {"at": 80}, "today": {"at": 50}, "budget": {"today": 100}
                }),
                2,
                ["ok", "warning", "warning", "unknown", "ok", "ok", "ok"],
                vec!["crossed", "crossed", "unknown", "clear"],
            ),
            (
                serde_json::json!({
                    "planWindows": {
                        "claude-seven-day": {"at": 80}, "claude-five-hour": {},
                        "claude-seven-day-opus": {"at": 0}, "undeclared-window": {"at": 0}
                    },
                    "budget": {"today": 100}
                }),
                1,
                ["warning", "ok", "ok", "unknown", "ok", "ok", "ok"],
                vec!["crossed", "unknown"],
            ),
        ] {
            let request = CString::new(
                serde_json::json!({
                    "snapshot": snapshot,
                    "settings": {"connections": {"anthropic.plan": rules}}
                })
                .to_string(),
            )
            .expect("request has no null bytes");
            let value = unsafe { ward_pulse_apply_alert_settings_result_json(request.as_ptr()) };
            assert!(!value.is_null());
            let result: serde_json::Value = serde_json::from_str(
                unsafe { CStr::from_ptr(value) }
                    .to_str()
                    .expect("result is UTF-8"),
            )
            .expect("parse result JSON");
            unsafe { ward_pulse_string_free(value) };

            assert_eq!(result["status"], "success");
            assert_eq!(result.as_object().unwrap().len(), 2);
            let applied: serde_json::Value =
                serde_json::from_str(result["dashboardJson"].as_str().expect("dashboard JSON"))
                    .expect("parse dashboard JSON");
            assert_eq!(applied["alerts"].as_array().unwrap().len(), alert_count);
            let conditions = applied["alertConditions"].as_array().unwrap();
            assert_eq!(
                conditions
                    .iter()
                    .map(|condition| condition["state"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                condition_states
            );
            assert_eq!(
                conditions
                    .iter()
                    .filter_map(|condition| condition.get("alert"))
                    .cloned()
                    .collect::<Vec<_>>(),
                *applied["alerts"].as_array().unwrap()
            );
            let decoded: DashboardSnapshot = serde_json::from_value(applied.clone()).unwrap();
            assert_eq!(serde_json::to_value(decoded).unwrap(), applied);
            let account = &applied["accounts"][0];
            assert_eq!(account["status"], "warning");
            assert_eq!(account["today"], raw_today);
            assert_eq!(
                account["allowances"]
                    .as_array()
                    .unwrap()
                    .iter()
                    .map(|window| window["status"].as_str().unwrap())
                    .collect::<Vec<_>>(),
                statuses
            );
            assert!(applied["todayTotal"]["usedPercent"].is_null());
            assert!(applied["watchSummary"]["todayUsedPercent"].is_null());
        }
    }

    #[test]
    fn merge_api_describes_invalid_snapshot_json() {
        let error = merge_dashboard_snapshots_json("{}").expect_err("reject invalid snapshots");

        assert!(error
            .to_string()
            .contains("failed to deserialize dashboard snapshots"));
    }

    #[test]
    fn result_api_describes_invalid_openai_report_json() {
        let request = CString::new("{}").expect("request has no null bytes");

        let value = unsafe { ward_pulse_openai_dashboard_snapshot_result_json(request.as_ptr()) };
        assert!(!value.is_null());

        let result: serde_json::Value = serde_json::from_str(
            unsafe { CStr::from_ptr(value) }
                .to_str()
                .expect("result is UTF-8"),
        )
        .expect("parse result JSON");
        assert_eq!(result["status"], "error");
        assert!(result["message"]
            .as_str()
            .expect("error message")
            .contains("invalid OpenAI report JSON"));

        unsafe { ward_pulse_string_free(value) };
    }
}
