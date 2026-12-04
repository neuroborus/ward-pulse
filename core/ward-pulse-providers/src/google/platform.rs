use std::collections::{BTreeMap, BTreeSet};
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
    supports_tokens: false,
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
    supports_dated_model_history: false,
    supports_cost_model_breakdown: false,
    supports_workspace_breakdown: false,
    supports_active_agents: false,
    budget_periods: &[],
    budget_spend_coverage: BudgetSpendCoverage::CurrentDay,
};

const COVERED_DAYS: usize = 30;
const MICROS_PER_DAY: i64 = SECONDS_PER_DAY * MICROS_PER_SECOND;
const VISIBILITY_DELAY_MICROS: i64 = 180 * MICROS_PER_SECOND;
const REQUEST_COUNT: &str = "serviceruntime.googleapis.com/api/request_count";
const GEMINI_SERVICE: &str = "generativelanguage.googleapis.com";

#[derive(Debug)]
pub struct GeminiApiReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum GeminiApiReportError {
    Json(serde_json::Error),
    InvalidScope,
    IncompleteRead,
    InvalidCoverage,
    InvalidSeries,
    DuplicatePoint,
    InvalidCount,
}

impl fmt::Display for GeminiApiReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid Gemini API report JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidScope => formatter.write_str("unverified Gemini API project or service"),
            Self::IncompleteRead => formatter.write_str("incomplete Gemini API Monitoring read"),
            Self::InvalidCoverage => formatter.write_str("invalid Gemini API usage coverage"),
            Self::InvalidSeries => formatter.write_str("invalid Gemini API request-count series"),
            Self::DuplicatePoint => formatter.write_str("duplicate Gemini API daily point"),
            Self::InvalidCount => formatter.write_str("invalid Gemini API request count"),
        }
    }
}

impl Error for GeminiApiReportError {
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
    project_id: String,
    requested_at_micros: i64,
    retrieved_at_micros: i64,
    pages: Vec<ReportPage>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct ReportPage {
    page_token: Option<String>,
    response_json: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct MonitoringPage {
    #[serde(default)]
    time_series: Vec<Series>,
    next_page_token: Option<String>,
    #[serde(default)]
    execution_errors: Vec<serde::de::IgnoredAny>,
    #[serde(rename = "unit")]
    _unit: Option<String>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Series {
    resource: Labels,
    metric: Labels,
    metric_kind: String,
    value_type: String,
    points: Vec<Point>,
}

#[derive(Deserialize)]
struct Labels {
    #[serde(rename = "type")]
    kind: String,
    #[serde(default)]
    labels: BTreeMap<String, String>,
}

#[derive(Deserialize)]
struct Point {
    interval: Interval,
    value: Option<PointValue>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Interval {
    start_time: String,
    end_time: String,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase", deny_unknown_fields)]
struct PointValue {
    int64_value: Option<String>,
}

#[derive(Default)]
struct DailyCount {
    requests: Option<i64>,
    incomplete: bool,
}

impl DailyCount {
    fn add(&mut self, value: Option<String>) -> Result<(), GeminiApiReportError> {
        let Some(value) = value else {
            self.incomplete = true;
            return Ok(());
        };
        let count = value
            .parse::<i64>()
            .ok()
            .filter(|count| *count >= 0)
            .ok_or(GeminiApiReportError::InvalidCount)?;
        self.requests = Some(
            self.requests
                .unwrap_or_default()
                .checked_add(count)
                .ok_or(GeminiApiReportError::InvalidCount)?,
        );
        Ok(())
    }
}

fn utc_timestamp(micros: i64) -> Result<DateTimeUtc, GeminiApiReportError> {
    utc_from_unix_parts(
        micros.div_euclid(MICROS_PER_SECOND),
        micros.rem_euclid(MICROS_PER_SECOND),
    )
    .filter(|stamp| {
        let text = stamp.as_str();
        text.as_bytes().get(4) == Some(&b'-')
            && text.starts_with(|character: char| character.is_ascii_digit())
            && !text.starts_with("0000")
    })
    .ok_or(GeminiApiReportError::InvalidCoverage)
}

// Monitoring emits UTC timestamps and can spell whole seconds with zero fractions.
fn whole_seconds(timestamp: &str) -> Option<&str> {
    let body = timestamp.strip_suffix('Z')?;
    if let Some((seconds, fraction)) = body.split_once('.') {
        return (matches!(fraction.len(), 3 | 6 | 9)
            && fraction.bytes().all(|digit| digit == b'0'))
        .then_some(seconds);
    }
    Some(body)
}

/// Normalizes a complete page chain of project-scoped, daily Gemini API DELTA counts.
pub fn gemini_api_platform_snapshot_from_report_json(
    report_json: &str,
) -> Result<GeminiApiReportSnapshot, GeminiApiReportError> {
    use GeminiApiReportError::*;

    let report: Report = serde_json::from_str(report_json).map_err(Json)?;
    if report.project_id.is_empty() || report.project_id.trim() != report.project_id {
        return Err(InvalidScope);
    }
    if report.requested_at_micros > report.retrieved_at_micros {
        return Err(InvalidCoverage);
    }
    let end_day = report.requested_at_micros.div_euclid(MICROS_PER_DAY);
    let start_day = end_day - COVERED_DAYS as i64;
    let boundaries = (start_day..=end_day)
        .map(|day| {
            day.checked_mul(MICROS_PER_DAY)
                .ok_or(InvalidCoverage)
                .and_then(utc_timestamp)
        })
        .collect::<Result<Vec<_>, _>>()?;
    let mut daily: [DailyCount; COVERED_DAYS] = Default::default();
    let mut series_days = BTreeMap::new();
    let mut cursors = BTreeSet::new();
    let mut expected_token = None;
    let mut pages = report.pages.into_iter().peekable();
    if pages.peek().is_none() {
        return Err(IncompleteRead);
    }
    while let Some(page) = pages.next() {
        if page.page_token != expected_token {
            return Err(IncompleteRead);
        }
        let page: MonitoringPage = serde_json::from_str(&page.response_json).map_err(Json)?;
        expected_token = page.next_page_token.filter(|token| !token.is_empty());
        if !page.execution_errors.is_empty()
            || expected_token.is_some() != pages.peek().is_some()
            || expected_token
                .as_ref()
                .is_some_and(|token| !cursors.insert(token.clone()))
        {
            return Err(IncompleteRead);
        }
        for series in page.time_series {
            if series.resource.kind != "consumed_api"
                || series.resource.labels.get("project_id") != Some(&report.project_id)
                || series.resource.labels.get("service").map(String::as_str) != Some(GEMINI_SERVICE)
            {
                return Err(InvalidScope);
            }
            if series.metric.kind != REQUEST_COUNT
                || series.metric_kind != "DELTA"
                || series.value_type != "INT64"
            {
                return Err(InvalidSeries);
            }
            if series.points.is_empty() {
                return Err(IncompleteRead);
            }
            // A series can continue on a later page. Check its full identity per day.
            let seen = series_days
                .entry((series.resource.labels, series.metric.labels))
                .or_insert([false; COVERED_DAYS]);
            for point in series.points {
                let start = whole_seconds(&point.interval.start_time).ok_or(InvalidCoverage)?;
                let end = whole_seconds(&point.interval.end_time).ok_or(InvalidCoverage)?;
                let index = boundaries
                    .windows(2)
                    .position(|pair| {
                        pair[0].as_str().strip_suffix('Z') == Some(start)
                            && pair[1].as_str().strip_suffix('Z') == Some(end)
                    })
                    .ok_or(InvalidCoverage)?;
                if std::mem::replace(&mut seen[index], true) {
                    return Err(DuplicatePoint);
                }
                daily[index].add(point.value.and_then(|value| value.int64_value))?;
            }
        }
    }

    let retrieved_at = utc_timestamp(report.retrieved_at_micros)?;
    let latest_day_delayed =
        report.requested_at_micros.rem_euclid(MICROS_PER_DAY) < VISIBILITY_DELAY_MICROS;
    let buckets = daily
        .into_iter()
        .enumerate()
        .map(|(index, count)| UsageBucket {
            start_at: boundaries[index].clone(),
            end_at: boundaries[index + 1].clone(),
            cost: None,
            input_tokens: None,
            output_tokens: None,
            cached_tokens: None,
            total_tokens: None,
            token_total_unavailable: false,
            requests: if count.incomplete || (latest_day_delayed && index + 1 == COVERED_DAYS) {
                None
            } else {
                count.requests.map(|requests| requests as u64)
            },
            model: None,
            project: None,
            user: None,
        })
        .collect();
    let provider_snapshot = ProviderSnapshot {
        account_id: report.account_id,
        source: ProviderSource::connection(ProviderConnectionId::GoogleGeminiApiPlatform),
        history_owner: None,
        status: ProviderStatus::Ok,
        today: calculate_budget_state(BudgetPeriod::Today, None, None, None),
        week: calculate_budget_state(BudgetPeriod::Week, None, None, None),
        month: calculate_budget_state(BudgetPeriod::Month, None, None, None),
        budget_coverage_end_exclusive: None,
        usage_coverage: Some(UsageCoverage {
            start_at: boundaries[0].clone(),
            end_exclusive: boundaries[COVERED_DAYS].clone(),
        }),
        api_funds_available: None,
        credits: Vec::new(),
        allowances: Vec::new(),
        buckets,
        model_breakdown: Vec::new(),
        last_successful_sync_at: Some(retrieved_at.clone()),
        last_error: None,
    };
    Ok(GeminiApiReportSnapshot {
        generated_at: retrieved_at,
        provider_snapshot,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::{json, Value};

    const PAGE_1: &str =
        include_str!("../../../../fixtures/providers/google/gemini_monitoring_page_1.json");
    const PAGE_2: &str =
        include_str!("../../../../fixtures/providers/google/gemini_monitoring_page_2.json");
    const END_MICROS: i64 = 1_709_251_200_000_000;

    fn normalize(
        pages: Value,
        requested_at: i64,
    ) -> Result<GeminiApiReportSnapshot, GeminiApiReportError> {
        gemini_api_platform_snapshot_from_report_json(
            &json!({
                "accountId": "google-project-local",
                "projectId": "project-example",
                "requestedAtMicros": requested_at,
                "retrievedAtMicros": requested_at + MICROS_PER_SECOND,
                "pages": pages,
            })
            .to_string(),
        )
    }

    fn pages(page_2: &str) -> Value {
        json!([
            {"responseJson": PAGE_1},
            {"pageToken": "synthetic-page-2", "responseJson": page_2},
        ])
    }

    #[test]
    fn gemini_paged_history_assigns_midnight_to_the_closed_day() {
        let report = normalize(pages(PAGE_2), END_MICROS + VISIBILITY_DELAY_MICROS).unwrap();
        let account = report.provider_snapshot;
        let coverage = account.usage_coverage.unwrap();
        assert_eq!(coverage.start_at.as_str(), "2024-01-31T00:00:00Z");
        assert_eq!(coverage.end_exclusive.as_str(), "2024-03-01T00:00:00Z");
        assert_eq!(account.buckets.len(), COVERED_DAYS);
        assert_eq!(account.buckets[0].end_at.as_str(), "2024-02-01T00:00:00Z");
        assert_eq!(account.buckets[0].requests, Some(11));
        assert_eq!(account.buckets[1].requests, None);
        assert_eq!(account.buckets[2].requests, Some(4));
        assert_eq!(account.buckets[29].requests, Some(0));
        assert_eq!(account.last_successful_sync_at, Some(report.generated_at));
        assert_eq!(
            &account.buckets.last().unwrap().end_at,
            &coverage.end_exclusive
        );
    }

    #[test]
    fn gemini_delayed_and_incomplete_days_stay_unknown() {
        let mut page: Value = serde_json::from_str(PAGE_2).unwrap();
        page["timeSeries"][1]["points"][0]
            .as_object_mut()
            .unwrap()
            .remove("value");
        // The response arrives after the delay, but the query was issued inside it.
        let account = normalize(
            pages(&page.to_string()),
            END_MICROS + VISIBILITY_DELAY_MICROS - 1,
        )
        .unwrap()
        .provider_snapshot;
        assert_eq!(account.buckets[0].requests, None);
        assert_eq!(account.buckets[2].requests, Some(4));
        assert_eq!(account.buckets[29].requests, None);

        let empty = normalize(json!([{"responseJson": "{}"}]), END_MICROS).unwrap();
        assert_eq!(empty.provider_snapshot.buckets.len(), COVERED_DAYS);
        assert!(empty
            .provider_snapshot
            .buckets
            .iter()
            .all(|bucket| bucket.requests.is_none()));
    }

    #[test]
    fn gemini_rejects_an_incomplete_page_chain() {
        let mut wrong_cursor = pages(PAGE_2);
        wrong_cursor[1]["pageToken"] = json!("foreign-page-2");
        let mut repeated_cursor = pages(PAGE_1);
        repeated_cursor
            .as_array_mut()
            .unwrap()
            .push(json!({"pageToken": "synthetic-page-2", "responseJson": PAGE_2}));
        for chain in [
            json!([]),
            json!([{"responseJson": PAGE_1}]),
            wrong_cursor,
            repeated_cursor,
            pages(r#"{"executionErrors":[{"code":13}]}"#),
        ] {
            assert!(matches!(
                normalize(chain, END_MICROS),
                Err(GeminiApiReportError::IncompleteRead)
            ));
        }
    }

    #[test]
    fn gemini_validates_scope_on_every_series() {
        for (label, foreign) in [
            ("project_id", "sibling-project"),
            ("service", "aiplatform.googleapis.com"),
        ] {
            let mut page: Value = serde_json::from_str(PAGE_2).unwrap();
            page["timeSeries"][2]["resource"]["labels"][label] = json!(foreign);
            assert!(matches!(
                normalize(pages(&page.to_string()), END_MICROS),
                Err(GeminiApiReportError::InvalidScope)
            ));
        }
    }

    #[test]
    fn gemini_rejects_unverified_or_duplicate_daily_bins() {
        let mut page: Value = serde_json::from_str(PAGE_2).unwrap();
        for (start, end) in [
            ("2024-01-30T00:00:00Z", "2024-01-31T00:00:00Z"),
            ("2024-01-30T23:59:59Z", "2024-01-31T23:59:59Z"),
            ("2024-02-29T00:00:01Z", "2024-03-01T00:00:01Z"),
            ("2024-02-02T00:00:00Z", "2024-02-03T00:00:00.001Z"),
        ] {
            page["timeSeries"][0]["points"][0]["interval"] =
                json!({"startTime": start, "endTime": end});
            assert!(matches!(
                normalize(pages(&page.to_string()), END_MICROS),
                Err(GeminiApiReportError::InvalidCoverage)
            ));
        }
        page["timeSeries"][0]["points"][0]["interval"] =
            json!({"startTime": "2024-01-31T00:00:00Z", "endTime": "2024-02-01T00:00:00Z"});
        assert!(matches!(
            normalize(pages(&page.to_string()), END_MICROS),
            Err(GeminiApiReportError::DuplicatePoint)
        ));
    }

    #[test]
    fn gemini_rejects_invalid_counts_and_daily_overflow() {
        for count in ["-1", "1.5", "9223372036854775807"] {
            let mut page: Value = serde_json::from_str(PAGE_2).unwrap();
            page["timeSeries"][1]["points"][0]["value"]["int64Value"] = json!(count);
            assert!(matches!(
                normalize(pages(&page.to_string()), END_MICROS),
                Err(GeminiApiReportError::InvalidCount)
            ));
        }
    }
}
