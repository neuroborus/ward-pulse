use std::fmt;

use serde::Deserialize;
use ward_pulse_core::alerts::AllowanceId;
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    AllowanceSource, AllowanceState, BudgetPeriod, ProviderConnectionId, ProviderSnapshot,
    ProviderSource,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::allowance::{percent_status, worst_status};
use crate::report_time::{utc_from_unix_parts, MICROS_PER_SECOND};
use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: false,
    supports_tokens: false,
    supports_requests: false,
    supports_credits: false,
    supports_prepaid_wallet: false,
    phone_daily_count_allowance_id: None,
    supports_plan_allowances: true,
    plan_allowance_ids: &[
        AllowanceId::Exact("five-hour"),
        AllowanceId::Exact("weekly"),
    ],
    purchased_allowance_ids: &[],
    purchased_allowance: PurchasedAllowance::None,
    usage_buckets: BucketCapabilities::NONE,
    cost_buckets: BucketCapabilities::NONE,
    supports_usage_model_breakdown: false,
    supports_dated_model_history: false,
    supports_cost_model_breakdown: false,
    supports_workspace_breakdown: false,
    supports_active_agents: false,
    budget_periods: &[],
    budget_spend_coverage: BudgetSpendCoverage::CurrentDay,
};

#[derive(Debug)]
pub struct GooglePlanSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum GooglePlanReportError {
    Json(serde_json::Error),
    UnboundAccount,
    InvalidObservationTime,
    InvalidWindows,
}

impl fmt::Display for GooglePlanReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid Google Plan report JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::UnboundAccount => {
                formatter.write_str("Google Plan report has no matching account")
            }
            Self::InvalidObservationTime => {
                formatter.write_str("invalid Google Plan observation time")
            }
            Self::InvalidWindows => formatter.write_str("invalid Google Plan windows"),
        }
    }
}

impl std::error::Error for GooglePlanReportError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Json(error) => Some(error),
            _ => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Report {
    connection: String,
    selected_account_scope: String,
    requested_at_micros: i64,
    received_at_micros: i64,
    observation: Observation,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Observation {
    connection: String,
    account_scope: String,
    observed_at_micros: i64,
    five_hour: Option<Window>,
    weekly: Window,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct Window {
    used_percent: Option<f64>,
    verified_reset_at_micros: Option<i64>,
}

impl Window {
    fn allowance(
        self,
        id: &str,
        label: &str,
        minutes: u64,
        observed_at_micros: i64,
    ) -> Result<AllowanceState, GooglePlanReportError> {
        if self
            .used_percent
            .is_some_and(|percent| !(0.0..=100.0).contains(&percent))
        {
            return Err(GooglePlanReportError::InvalidWindows);
        }
        let resets_at = self
            .verified_reset_at_micros
            .filter(|reset| *reset > observed_at_micros)
            .and_then(utc_from_micros);

        Ok(AllowanceState {
            recovery_requirements: None,
            id: id.into(),
            source: AllowanceSource::Plan,
            label: label.into(),
            used_percent: self.used_percent,
            used: None,
            limit: None,
            remaining: None,
            unlimited: false,
            window_minutes: Some(minutes),
            resets_at,
            status: percent_status(self.used_percent),
        })
    }
}

fn utc_from_micros(micros: i64) -> Option<DateTimeUtc> {
    utc_from_unix_parts(
        micros.div_euclid(MICROS_PER_SECOND),
        micros.rem_euclid(MICROS_PER_SECOND),
    )
    .filter(|stamp| {
        let bytes = stamp.as_str().as_bytes();
        bytes.get(4) == Some(&b'-') && bytes[..4].iter().all(u8::is_ascii_digit)
    })
}

/// Normalizes a scoped observation from a qualified foreground handoff.
/// The phone authenticates the handoff and supplies the selected scope and read interval.
pub fn google_plan_snapshot_from_report_json(
    report_json: &str,
) -> Result<GooglePlanSnapshot, GooglePlanReportError> {
    use GooglePlanReportError::{InvalidObservationTime, InvalidWindows, Json, UnboundAccount};

    let report: Report = serde_json::from_str(report_json).map_err(Json)?;
    let observation = report.observation;
    let (connection, requires_five_hour) =
        match ProviderConnectionId::from_storage_key(&report.connection) {
            Some(id @ ProviderConnectionId::GoogleGeminiAppsPlan) => (id, true),
            Some(id @ ProviderConnectionId::GoogleAntigravityPlan) => (id, false),
            _ => return Err(UnboundAccount),
        };
    let scope = report.selected_account_scope.as_str();
    if report.connection != observation.connection
        || scope.is_empty()
        || scope.len() > 320
        || scope.trim() != scope
        || scope.chars().any(char::is_control)
        || scope != observation.account_scope
    {
        return Err(UnboundAccount);
    }

    let observed = observation.observed_at_micros;
    if !(report.requested_at_micros..=report.received_at_micros).contains(&observed) {
        return Err(InvalidObservationTime);
    }
    let generated_at = utc_from_micros(observed).ok_or(InvalidObservationTime)?;

    let mut allowances = Vec::new();
    if let Some(window) = observation.five_hour {
        allowances.push(window.allowance("five-hour", "Five-hour", 300, observed)?);
    } else if requires_five_hour {
        return Err(InvalidWindows);
    }
    allowances.push(
        observation
            .weekly
            .allowance("weekly", "Weekly", 10_080, observed)?,
    );
    Ok(GooglePlanSnapshot {
        provider_snapshot: ProviderSnapshot {
            account_id: connection.storage_key().into(),
            source: ProviderSource::connection(connection),
            history_owner: None,
            status: worst_status(&allowances),
            today: calculate_budget_state(BudgetPeriod::Today, None, None, None),
            week: calculate_budget_state(BudgetPeriod::Week, None, None, None),
            month: calculate_budget_state(BudgetPeriod::Month, None, None, None),
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
            api_funds_available: None,
            credits: Vec::new(),
            allowances,
            buckets: Vec::new(),
            model_breakdown: Vec::new(),
            last_successful_sync_at: Some(generated_at.clone()),
            last_error: None,
        },
        generated_at,
    })
}

#[cfg(test)]
mod tests {
    use serde_json::{json, Value};
    use ward_pulse_core::model::ProviderStatus;

    use super::*;

    const GEMINI: &str =
        include_str!("../../../../fixtures/providers/google/gemini_apps_allowance.json");
    const ANTIGRAVITY: &str =
        include_str!("../../../../fixtures/providers/google/antigravity_allowance.json");

    #[test]
    fn keeps_sources_windows_status_and_zero_independent() {
        let gemini = google_plan_snapshot_from_report_json(GEMINI)
            .unwrap()
            .provider_snapshot;
        let cli = google_plan_snapshot_from_report_json(ANTIGRAVITY)
            .unwrap()
            .provider_snapshot;
        assert_ne!(gemini.account_id, cli.account_id);
        assert_eq!(gemini.status, ProviderStatus::Ok);
        assert_eq!(gemini.allowances[0].used_percent, Some(0.0));
        assert!(gemini.allowances[0].resets_at.is_none());
        assert_eq!(
            gemini.allowances[1].resets_at.as_ref().unwrap().as_str(),
            "2026-12-07T08:00:00Z"
        );
        assert_eq!(cli.status, ProviderStatus::RateLimited);
        assert_eq!(cli.allowances.len(), 1);
        assert_eq!(cli.allowances[0].id, gemini.allowances[1].id);
        assert_eq!(cli.allowances[0].used_percent, Some(100.0));
    }

    #[test]
    fn verified_eligibility_survives_missing_five_hour_reading() {
        let mut report: Value = serde_json::from_str(ANTIGRAVITY).unwrap();
        report["observation"]["fiveHour"] = json!({});
        let cli = google_plan_snapshot_from_report_json(&report.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(cli.allowances[0].id, "five-hour");
        assert_eq!(cli.allowances[0].status, ProviderStatus::Unknown);
        assert_eq!(cli.allowances[0].used_percent, None);
    }

    #[test]
    fn keeps_qualified_windows_when_their_readings_are_unavailable() {
        let mut cli_report: Value = serde_json::from_str(ANTIGRAVITY).unwrap();
        cli_report["observation"]["weekly"] = json!({});
        let cli = google_plan_snapshot_from_report_json(&cli_report.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(cli.status, ProviderStatus::Unknown);
        assert_eq!(cli.allowances.len(), 1);
        assert_eq!(cli.allowances[0].id, "weekly");
        assert_eq!(cli.allowances[0].used_percent, None);

        let mut gemini_report: Value = serde_json::from_str(GEMINI).unwrap();
        gemini_report["observation"]["fiveHour"] = json!({});
        let gemini = google_plan_snapshot_from_report_json(&gemini_report.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(gemini.allowances[0].id, "five-hour");
        assert_eq!(gemini.allowances[0].used_percent, None);
        assert_eq!(gemini.allowances[1].used_percent, Some(53.25));
    }

    #[test]
    fn rejects_unbound_stale_or_invalid_observations() {
        let input: Value = serde_json::from_str(GEMINI).unwrap();
        for (field, value) in [
            (
                "accountScope",
                json!(["first@example.invalid", "second@example.invalid"]),
            ),
            ("accountScope", json!("sibling@example.invalid")),
            ("connection", json!("google.antigravity.plan")),
            ("observedAtMicros", json!(1_796_284_799_999_999_i64)),
            ("observedAtMicros", json!(1_800_000_000_000_000_i64)),
            ("fiveHour", Value::Null),
            ("weekly", json!({"usedPercent": 101})),
        ] {
            let mut report = input.clone();
            report["observation"][field] = value;
            assert!(
                google_plan_snapshot_from_report_json(&report.to_string()).is_err(),
                "{field}"
            );
        }
    }
}
