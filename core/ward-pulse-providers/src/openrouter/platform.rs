use std::collections::BTreeMap;
use std::error::Error;
use std::fmt;

use serde::Deserialize;
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    BudgetPeriod, ProviderConnectionId, ProviderSnapshot, ProviderSource, ProviderStatus,
    UsageBucket, UsageCoverage,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::report_time::{utc_from_unix_parts, MICROS_PER_SECOND, SECONDS_PER_DAY};
use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: false,
    supports_tokens: true,
    supports_requests: true,
    supports_credits: false,
    supports_prepaid_wallet: false,
    phone_daily_count_allowance_id: None,
    supports_plan_allowances: false,
    plan_allowance_ids: &[],
    purchased_allowance_ids: &[],
    purchased_allowance: PurchasedAllowance::None,
    usage_buckets: BucketCapabilities::DAILY,
    cost_buckets: BucketCapabilities::NONE,
    supports_usage_model_breakdown: false,
    supports_dated_model_history: true,
    supports_cost_model_breakdown: false,
    supports_workspace_breakdown: false,
    supports_active_agents: false,
    budget_periods: &[],
    budget_spend_coverage: BudgetSpendCoverage::CurrentDay,
};

const COVERED_DAYS: i64 = 30;
const MICROS_PER_DAY: i64 = SECONDS_PER_DAY * MICROS_PER_SECOND;

#[derive(Debug)]
pub struct OpenRouterReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum OpenRouterReportError {
    Json(serde_json::Error),
    InvalidWorkspace,
    InvalidCoverage,
    InvalidModel,
    NumericOverflow,
}

impl fmt::Display for OpenRouterReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid OpenRouter activity JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidWorkspace => formatter.write_str("unverified OpenRouter workspace"),
            Self::InvalidCoverage => formatter.write_str("invalid OpenRouter activity coverage"),
            Self::InvalidModel => formatter.write_str("missing OpenRouter activity model"),
            Self::NumericOverflow => formatter.write_str("OpenRouter activity count overflow"),
        }
    }
}

impl Error for OpenRouterReportError {
    fn source(&self) -> Option<&(dyn Error + 'static)> {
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
    workspace_id: String,
    requested_at_micros: i64,
    retrieved_at_micros: i64,
    activity_json: String,
}

#[derive(Deserialize)]
struct Activity {
    data: Vec<ActivityRow>,
}

#[derive(Deserialize)]
struct ActivityRow {
    workspace_id: Option<String>,
    date: String,
    model: String,
    requests: Option<u64>,
    prompt_tokens: Option<u64>,
    completion_tokens: Option<u64>,
}

#[derive(Default)]
struct Count {
    sum: u64,
    missing: bool,
}

impl Count {
    fn add(&mut self, value: Option<u64>) -> Result<(), OpenRouterReportError> {
        self.missing |= value.is_none();
        self.sum = add_counts(self.sum, value.unwrap_or(0))?;
        Ok(())
    }

    fn reported(&self) -> Option<u64> {
        (!self.missing).then_some(self.sum)
    }
}

#[derive(Default)]
struct Counts {
    requests: Count,
    prompt_tokens: Count,
    completion_tokens: Count,
}

fn add_counts(left: u64, right: u64) -> Result<u64, OpenRouterReportError> {
    // Keep the result exactly representable by Dart's signed native integers.
    left.checked_add(right)
        .filter(|sum| *sum <= i64::MAX as u64)
        .ok_or(OpenRouterReportError::NumericOverflow)
}

fn midnight(day: i64) -> Result<DateTimeUtc, OpenRouterReportError> {
    utc_from_unix_parts(day * SECONDS_PER_DAY, 0)
        .filter(|stamp| {
            stamp.as_str().len() == 20 && stamp.as_str().starts_with(|c: char| c.is_ascii_digit())
        })
        .ok_or(OpenRouterReportError::InvalidCoverage)
}

/// Normalizes one workspace activity response received within a single UTC day.
pub fn openrouter_platform_snapshot_from_report_json(
    report_json: &str,
) -> Result<OpenRouterReportSnapshot, OpenRouterReportError> {
    use OpenRouterReportError::{InvalidCoverage, InvalidModel, InvalidWorkspace, Json};

    let report: Report = serde_json::from_str(report_json).map_err(Json)?;
    if report.workspace_id.trim().is_empty() {
        return Err(InvalidWorkspace);
    }
    let end_day = report.retrieved_at_micros.div_euclid(MICROS_PER_DAY);
    if report.requested_at_micros > report.retrieved_at_micros
        || report.requested_at_micros.div_euclid(MICROS_PER_DAY) != end_day
    {
        return Err(InvalidCoverage);
    }
    let start_day = end_day - COVERED_DAYS;
    let boundaries = (start_day..=end_day)
        .map(midnight)
        .collect::<Result<Vec<_>, _>>()?;
    let days: BTreeMap<_, _> = boundaries
        .windows(2)
        .map(|pair| (&pair[0].as_str()[..10], (&pair[0], &pair[1])))
        .collect();
    let activity: Activity = serde_json::from_str(&report.activity_json).map_err(Json)?;
    let mut by_model_day = BTreeMap::<_, Counts>::new();
    for row in activity.data {
        if row.workspace_id.as_deref() != Some(report.workspace_id.as_str()) {
            return Err(InvalidWorkspace);
        }
        let &(start, end) = days.get(row.date.as_str()).ok_or(InvalidCoverage)?;
        if row.model.trim().is_empty() {
            return Err(InvalidModel);
        }
        let counts = by_model_day.entry((start, end, row.model)).or_default();
        counts.requests.add(row.requests)?;
        counts.prompt_tokens.add(row.prompt_tokens)?;
        counts.completion_tokens.add(row.completion_tokens)?;
    }

    let buckets = by_model_day
        .into_iter()
        .map(|((start, end, model), counts)| {
            let input_tokens = counts.prompt_tokens.reported();
            let output_tokens = counts.completion_tokens.reported();
            // The API already includes cached and reasoning detail in these counts.
            let total_tokens = input_tokens
                .zip(output_tokens)
                .map(|(input, output)| add_counts(input, output))
                .transpose()?;
            Ok(UsageBucket {
                start_at: start.clone(),
                end_at: end.clone(),
                cost: None,
                input_tokens,
                output_tokens,
                cached_tokens: None,
                total_tokens,
                token_total_unavailable: total_tokens.is_none(),
                requests: counts.requests.reported(),
                model: Some(model),
                project: None,
                user: None,
            })
        })
        .collect::<Result<Vec<_>, OpenRouterReportError>>()?;
    let retrieved_at = utc_from_unix_parts(
        report.retrieved_at_micros.div_euclid(MICROS_PER_SECOND),
        report.retrieved_at_micros.rem_euclid(MICROS_PER_SECOND),
    )
    .ok_or(InvalidCoverage)?;
    let snapshot = ProviderSnapshot {
        account_id: report.account_id,
        source: ProviderSource::connection(ProviderConnectionId::OpenRouterPlatform),
        history_owner: None,
        status: ProviderStatus::Ok,
        today: calculate_budget_state(BudgetPeriod::Today, None, None, None),
        week: calculate_budget_state(BudgetPeriod::Week, None, None, None),
        month: calculate_budget_state(BudgetPeriod::Month, None, None, None),
        budget_coverage_end_exclusive: None,
        usage_coverage: Some(UsageCoverage {
            start_at: boundaries[0].clone(),
            end_exclusive: boundaries[COVERED_DAYS as usize].clone(),
        }),
        api_funds_available: None,
        credits: Vec::new(),
        allowances: Vec::new(),
        buckets,
        model_breakdown: Vec::new(),
        last_successful_sync_at: Some(retrieved_at.clone()),
        last_error: None,
    };
    Ok(OpenRouterReportSnapshot {
        generated_at: retrieved_at,
        provider_snapshot: snapshot,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    const ACTIVITY: &str = include_str!("../../../../fixtures/providers/openrouter/activity.json");
    const MIDNIGHT: i64 = 1_709_251_200_000_000;

    fn normalize(
        activity_json: &str,
        requested_at: i64,
        retrieved_at: i64,
    ) -> Result<OpenRouterReportSnapshot, OpenRouterReportError> {
        openrouter_platform_snapshot_from_report_json(
            &json!({
                "accountId": "openrouter-local",
                "workspaceId": "workspace-example",
                "requestedAtMicros": requested_at,
                "retrievedAtMicros": retrieved_at,
                "activityJson": activity_json,
            })
            .to_string(),
        )
    }

    #[test]
    fn aggregates_endpoint_rows_by_day_and_model_without_inventing_counts() {
        let report = normalize(ACTIVITY, MIDNIGHT, MIDNIGHT + 123_456).unwrap();
        let snapshot = report.provider_snapshot;
        assert_eq!(report.generated_at.as_str(), "2024-03-01T00:00:00.123456Z");
        assert_eq!(snapshot.last_successful_sync_at, Some(report.generated_at));
        let coverage = snapshot.usage_coverage.unwrap();
        assert_eq!(coverage.start_at.as_str(), "2024-01-31T00:00:00Z");
        assert_eq!(coverage.end_exclusive.as_str(), "2024-03-01T00:00:00Z");
        assert_eq!(snapshot.buckets.len(), 3);

        let first = &snapshot.buckets[0];
        assert_eq!(first.start_at, coverage.start_at);
        assert_eq!(first.end_at.as_str(), "2024-02-01T00:00:00Z");
        assert_eq!(first.model.as_deref(), Some("example/model-a"));
        assert_eq!(first.requests, Some(5));
        assert_eq!(first.input_tokens, Some(200));
        assert_eq!(first.output_tokens, Some(50));
        assert_eq!(first.total_tokens, Some(250));
        assert_eq!(first.cost, None);

        let sparse = &snapshot.buckets[1];
        assert_eq!(sparse.start_at.as_str(), "2024-02-29T00:00:00Z");
        assert_eq!(sparse.end_at, coverage.end_exclusive);
        assert_eq!(sparse.model.as_deref(), Some("example/model-a"));
        assert_eq!(sparse.requests, None);
        assert_eq!(sparse.input_tokens, Some(12));
        assert_eq!(sparse.output_tokens, None);
        assert_eq!(sparse.total_tokens, None);
        assert!(sparse.token_total_unavailable);

        let zero = &snapshot.buckets[2];
        assert_eq!(zero.start_at, sparse.start_at);
        assert_eq!(zero.model.as_deref(), Some("example/model-b"));
        assert_eq!(zero.requests, Some(0));
        assert_eq!(zero.total_tokens, Some(0));
        assert!(!zero.token_total_unavailable);
        assert_eq!(snapshot.month.spent, None);
    }

    #[test]
    fn empty_activity_reports_coverage_without_zero_buckets() {
        let snapshot = normalize(r#"{"data":[]}"#, MIDNIGHT, MIDNIGHT)
            .unwrap()
            .provider_snapshot;
        assert!(snapshot.buckets.is_empty());
        assert_eq!(
            snapshot.usage_coverage.unwrap().end_exclusive.as_str(),
            "2024-03-01T00:00:00Z"
        );
    }

    #[test]
    fn rejects_foreign_and_unscoped_activity_rows() {
        let mut activity: Value = serde_json::from_str(ACTIVITY).unwrap();
        for workspace in [json!("another-workspace"), Value::Null] {
            activity["data"][4]["workspace_id"] = workspace;
            assert!(matches!(
                normalize(&activity.to_string(), MIDNIGHT, MIDNIGHT),
                Err(OpenRouterReportError::InvalidWorkspace)
            ));
        }
        activity["data"][4]
            .as_object_mut()
            .unwrap()
            .remove("workspace_id");
        assert!(matches!(
            normalize(&activity.to_string(), MIDNIGHT, MIDNIGHT),
            Err(OpenRouterReportError::InvalidWorkspace)
        ));
    }

    #[test]
    fn rejects_unproven_utc_day_boundaries() {
        let mut activity: Value = serde_json::from_str(ACTIVITY).unwrap();
        for day in ["2024-01-30", "2024-02-30", "2024-03-01"] {
            activity["data"][0]["date"] = json!(day);
            assert!(matches!(
                normalize(&activity.to_string(), MIDNIGHT, MIDNIGHT),
                Err(OpenRouterReportError::InvalidCoverage)
            ));
        }
        assert!(matches!(
            normalize(r#"{"data":[]}"#, MIDNIGHT - 1, MIDNIGHT),
            Err(OpenRouterReportError::InvalidCoverage)
        ));
    }

    #[test]
    fn rejects_counts_that_cannot_round_trip_exactly() {
        let mut activity: Value = serde_json::from_str(ACTIVITY).unwrap();
        activity["data"][0]["prompt_tokens"] = json!(i64::MAX);
        activity["data"][0]["completion_tokens"] = json!(1);
        assert!(matches!(
            normalize(&activity.to_string(), MIDNIGHT, MIDNIGHT),
            Err(OpenRouterReportError::NumericOverflow)
        ));
    }
}
