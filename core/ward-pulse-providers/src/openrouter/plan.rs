use std::fmt;

use serde::Deserialize;
use serde_json::{Map, Value};
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    AllowanceSource, AllowanceState, BudgetPeriod, ProviderConnectionId, ProviderSnapshot,
    ProviderSource, ProviderStatus, Quantity, QuantityUnit,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::report_time::{utc_from_unix_parts, MICROS_PER_SECOND, SECONDS_PER_DAY};
use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

const DAILY_REQUESTS_ID: &str = "free-model-daily-requests";
const MICROS_PER_DAY: i64 = SECONDS_PER_DAY * MICROS_PER_SECOND;

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: false,
    supports_tokens: false,
    supports_requests: true,
    supports_credits: false,
    supports_prepaid_wallet: false,
    phone_daily_count_allowance_id: Some(DAILY_REQUESTS_ID),
    supports_plan_allowances: false,
    plan_allowance_ids: &[],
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
pub struct OpenRouterPlanSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum OpenRouterPlanError {
    Json(serde_json::Error),
    InvalidResponse,
    InvalidObservationTime,
}

impl fmt::Display for OpenRouterPlanError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid OpenRouter Plan JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidResponse => formatter.write_str("invalid OpenRouter Plan response"),
            Self::InvalidObservationTime => {
                formatter.write_str("invalid OpenRouter Plan observation time")
            }
        }
    }
}

impl std::error::Error for OpenRouterPlanError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Json(error) => Some(error),
            _ => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Report {
    account_id: String,
    requested_at_micros: i64,
    retrieved_at_micros: i64,
    key_json: String,
}

#[derive(Default, Deserialize)]
struct DailyRequests {
    used: Option<u64>,
    limit: Option<u64>,
    remaining: Option<u64>,
}

fn redacted_label(label: &str) -> Option<&str> {
    let (prefix, suffix) = label.strip_prefix("sk-or-v1-")?.split_once("...")?;
    [prefix, suffix]
        .into_iter()
        .all(|part| (1..=4).contains(&part.len()) && part.bytes().all(|c| c.is_ascii_hexdigit()))
        .then_some(label)
}

fn requests(value: u64) -> Quantity {
    Quantity {
        value: value.to_string(),
        unit: QuantityUnit::Requests,
    }
}

/// Normalizes the daily counts from a current-key report observed on one UTC day.
pub fn openrouter_plan_snapshot_from_report_json(
    report_json: &str,
) -> Result<OpenRouterPlanSnapshot, OpenRouterPlanError> {
    use OpenRouterPlanError::{InvalidObservationTime, InvalidResponse, Json};

    let report: Report = serde_json::from_str(report_json).map_err(Json)?;
    let start = report.requested_at_micros;
    let end = report.retrieved_at_micros;
    if start > end || start.div_euclid(MICROS_PER_DAY) != end.div_euclid(MICROS_PER_DAY) {
        return Err(InvalidObservationTime);
    }
    let retrieved_at = utc_from_unix_parts(
        end.div_euclid(MICROS_PER_SECOND),
        end.rem_euclid(MICROS_PER_SECOND),
    )
    .filter(|stamp| {
        stamp.as_str().starts_with(|c: char| c.is_ascii_digit())
            && stamp.as_str().as_bytes().get(4) == Some(&b'-')
    })
    .ok_or(InvalidObservationTime)?;

    let mut response: Map<String, Value> =
        serde_json::from_str(&report.key_json).map_err(|_| InvalidResponse)?;
    let Some(Value::Object(mut data)) = response.remove("data") else {
        return Err(InvalidResponse);
    };
    let daily = match data.remove("free_model_daily_requests") {
        None | Some(Value::Null) => DailyRequests::default(),
        Some(value @ Value::Object(_)) => {
            serde_json::from_value(value).map_err(|_| InvalidResponse)?
        }
        Some(_) => return Err(InvalidResponse),
    };
    let title = "Free-model daily requests";
    let label = data
        .get("label")
        .and_then(Value::as_str)
        .and_then(redacted_label)
        .map_or_else(|| title.to_owned(), |label| format!("{title} · {label}"));

    Ok(OpenRouterPlanSnapshot {
        generated_at: retrieved_at.clone(),
        provider_snapshot: ProviderSnapshot {
            account_id: report.account_id,
            source: ProviderSource::connection(ProviderConnectionId::OpenRouterPlan),
            history_owner: None,
            status: ProviderStatus::Ok,
            today: calculate_budget_state(BudgetPeriod::Today, None, None, None),
            week: calculate_budget_state(BudgetPeriod::Week, None, None, None),
            month: calculate_budget_state(BudgetPeriod::Month, None, None, None),
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
            api_funds_available: None,
            credits: Vec::new(),
            allowances: vec![AllowanceState {
                recovery_requirements: None,
                id: DAILY_REQUESTS_ID.to_owned(),
                source: AllowanceSource::Plan,
                label,
                used_percent: None,
                used: daily.used.map(requests),
                limit: daily.limit.map(requests),
                remaining: daily.remaining.map(requests),
                unlimited: false,
                window_minutes: None,
                resets_at: None,
                status: ProviderStatus::Ok,
            }],
            buckets: Vec::new(),
            model_breakdown: Vec::new(),
            last_successful_sync_at: Some(retrieved_at),
            last_error: None,
        },
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const MIDNIGHT: i64 = 1_709_251_200_000_000;

    fn normalize(
        response: Value,
        start: i64,
        end: i64,
    ) -> Result<ProviderSnapshot, OpenRouterPlanError> {
        openrouter_plan_snapshot_from_report_json(
            &json!({
                "accountId": "openrouter-plan-local",
                "requestedAtMicros": start,
                "retrievedAtMicros": end,
                "keyJson": response.to_string(),
            })
            .to_string(),
        )
        .map(|report| report.provider_snapshot)
    }

    #[test]
    fn keeps_reported_counts_and_redacted_display_label() {
        let response = json!({"data": {
            "label": "sk-or-v1-123...abc",
            "free_model_daily_requests": {"used": 53, "limit": 50, "remaining": 0}
        }});
        let account = normalize(response, MIDNIGHT, MIDNIGHT + 1).unwrap();
        let allowance = &account.allowances[0];
        assert_eq!(allowance.used, Some(requests(53)));
        assert_eq!(allowance.limit, Some(requests(50)));
        assert_eq!(allowance.remaining, Some(requests(0)));
        assert!(allowance.label.ends_with("sk-or-v1-123...abc"));
        assert_eq!(allowance.used_percent, None);
        assert_eq!(allowance.resets_at, None);
        assert_eq!(account.today.spent, None);
    }

    #[test]
    fn missing_counts_are_independent_and_unmasked_labels_are_discarded() {
        let response = json!({"data": {
            "label": "unredacted label",
            "free_model_daily_requests": {"used": 0}
        }});
        let account = normalize(response, MIDNIGHT, MIDNIGHT + 1).unwrap();
        let allowance = &account.allowances[0];
        assert_eq!(allowance.used, Some(requests(0)));
        assert_eq!(allowance.limit, None);
        assert_eq!(allowance.remaining, None);
        assert_eq!(allowance.label, "Free-model daily requests");

        let account = normalize(json!({"data": {}}), MIDNIGHT, MIDNIGHT + 1).unwrap();
        let allowance = &account.allowances[0];
        assert_eq!(allowance.used, None);
        assert_eq!(allowance.limit, None);
        assert_eq!(allowance.remaining, None);
    }

    #[test]
    fn rejects_invalid_counts_and_response_shapes() {
        for response in [
            json!({}),
            json!({"data": []}),
            json!({"data": {"free_model_daily_requests": []}}),
            json!({"data": {"free_model_daily_requests": {"used": -1}}}),
            json!({"data": {"free_model_daily_requests": {"limit": 1.5}}}),
            json!({"data": {"free_model_daily_requests": {"remaining": "10"}}}),
        ] {
            assert!(normalize(response, MIDNIGHT, MIDNIGHT + 1).is_err());
        }
    }

    #[test]
    fn rejects_reads_that_cross_utc_midnight_or_go_backward() {
        for (start, end) in [(MIDNIGHT - 1, MIDNIGHT), (MIDNIGHT + 1, MIDNIGHT)] {
            assert!(matches!(
                normalize(json!({"data": {}}), start, end),
                Err(OpenRouterPlanError::InvalidObservationTime)
            ));
        }
    }
}
