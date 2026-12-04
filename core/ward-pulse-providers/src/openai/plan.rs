#[cfg(test)]
use ward_pulse_core::model::ProviderKind;

use std::collections::BTreeMap;
use std::error::Error as StdError;
use std::fmt;

use serde::Deserialize;
use ward_pulse_core::alerts::AllowanceId;
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    AllowanceSource, AllowanceState, BudgetPeriod, ProviderConnectionId, ProviderSnapshot,
    ProviderSource, ProviderStatus, Quantity, QuantityUnit, RecoveryRequirements, UsageBucket,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::allowance::{percent_status, worst_status};
use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub const PROVIDER_NAME: &str = "Codex";

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: false,
    supports_tokens: true,
    supports_requests: false,
    supports_credits: true,
    supports_prepaid_wallet: false,
    phone_daily_count_allowance_id: None,
    supports_plan_allowances: true,
    plan_allowance_ids: &[
        AllowanceId::Suffix("-primary"),
        AllowanceId::Suffix("-secondary"),
    ],
    purchased_allowance_ids: &[AllowanceId::Exact("codex-purchased-credits")],
    purchased_allowance: PurchasedAllowance::Balance,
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

#[derive(Clone, Debug, PartialEq)]
pub struct CodexReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum CodexReportError {
    Json(serde_json::Error),
    InvalidDate,
    InvalidQuantity,
    InvalidTimestamp,
}

impl fmt::Display for CodexReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid Codex account JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidDate => formatter.write_str("invalid Codex usage date"),
            Self::InvalidQuantity => formatter.write_str("invalid Codex credit quantity"),
            Self::InvalidTimestamp => formatter.write_str("invalid Codex reset timestamp"),
        }
    }
}

impl StdError for CodexReportError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        match self {
            Self::Json(error) => Some(error),
            Self::InvalidDate | Self::InvalidQuantity | Self::InvalidTimestamp => None,
        }
    }
}

pub fn codex_provider_snapshot_from_report_json(
    report_json: &str,
) -> Result<CodexReportSnapshot, CodexReportError> {
    let report: RawReport = serde_json::from_str(report_json).map_err(CodexReportError::Json)?;
    let rate_limits = report
        .rate_limits
        .rate_limits_by_limit_id
        .as_ref()
        .filter(|values| !values.is_empty())
        .map(|values| {
            values
                .iter()
                .map(|(id, limit)| (Some(id.as_str()), limit))
                .collect::<Vec<_>>()
        })
        .unwrap_or_else(|| vec![(None, &report.rate_limits.rate_limits)]);

    let mut allowances = Vec::new();
    for (map_id, rate_limit) in &rate_limits {
        let start = allowances.len();
        let primary = rate_limit
            .primary
            .as_ref()
            .filter(|window| window.is_reported());
        let secondary = rate_limit
            .secondary
            .as_ref()
            .filter(|window| window.is_reported());
        let both_windows = primary.is_some() && secondary.is_some();
        if let Some(window) = primary {
            allowances.push(plan_allowance(rate_limit, "primary", window, both_windows)?);
        }
        if let Some(window) = secondary {
            allowances.push(plan_allowance(
                rate_limit,
                "secondary",
                window,
                both_windows,
            )?);
        }
        let ids: Vec<String> = allowances[start..]
            .iter()
            .map(|allowance| allowance.id.clone())
            .collect();
        let id = rate_limit.limit_id.as_deref().unwrap_or("codex");
        let unique = rate_limits
            .iter()
            .filter(|(_, limit)| limit.limit_id.as_deref().unwrap_or("codex") == id)
            .count()
            == 1;
        let complete = unique
            && map_id.map_or(true, |map_id| map_id == id)
            && qualified_main_bucket(rate_limit);
        for allowance in &mut allowances[start..] {
            allowance.recovery_requirements = Some(RecoveryRequirements {
                allowance_ids: ids.clone(),
                complete,
            });
        }
    }

    if let Some(credits) = report.rate_limits.rate_limits.credits.as_ref() {
        if credits.has_credits || credits.unlimited {
            allowances.push(AllowanceState {
                recovery_requirements: None,
                id: "codex-purchased-credits".to_string(),
                source: AllowanceSource::Purchased,
                label: "Purchased credits".to_string(),
                used_percent: None,
                used: None,
                limit: None,
                remaining: credits
                    .balance
                    .as_deref()
                    .map(quantity_credits)
                    .transpose()?,
                unlimited: credits.unlimited,
                window_minutes: None,
                resets_at: None,
                status: ProviderStatus::Ok,
            });
        }
    }

    let status = worst_status(&allowances);
    let buckets = report
        .usage
        .daily_usage_buckets
        .unwrap_or_default()
        .into_iter()
        .map(usage_bucket)
        .collect::<Result<Vec<_>, _>>()?;
    let unknown_budget = |period| calculate_budget_state(period, None, None, None);
    let provider_snapshot = ProviderSnapshot {
        account_id: "codex-local".to_string(),
        source: ProviderSource::connection(ProviderConnectionId::OpenAiPlan),
        history_owner: None,
        status,
        today: unknown_budget(BudgetPeriod::Today),
        week: unknown_budget(BudgetPeriod::Week),
        month: unknown_budget(BudgetPeriod::Month),
        api_funds_available: None,
        credits: Vec::new(),
        allowances,
        buckets,
        model_breakdown: Vec::new(),
        last_successful_sync_at: Some(report.generated_at.clone()),
        last_error: None,
        budget_coverage_end_exclusive: None,
        usage_coverage: None,
    };

    Ok(CodexReportSnapshot {
        generated_at: report.generated_at,
        provider_snapshot,
    })
}

/// Qualification is bounded to the reported root included bucket. Status is
/// independent of room: access may be denied, reached, or backed by paid credit.
fn qualified_main_bucket(limit: &RawRateLimit) -> bool {
    let Some(evidence) = &limit.evidence else {
        return false;
    };
    let slot_matches = |state: SlotState, window: &Option<RawRateLimitWindow>| match (state, window)
    {
        (SlotState::Valid, Some(window)) => {
            window
                .used_percent
                .is_some_and(|percent| percent.is_finite() && percent >= 0.0)
                && window
                    .window_duration_mins
                    .is_some_and(|minutes| minutes > 0)
        }
        (SlotState::Null, None) => true,
        _ => false,
    };
    limit.limit_id.as_deref().unwrap_or("codex") == "codex"
        && evidence.bucket_id == "codex"
        && !evidence.loss
        && !evidence.collision
        && evidence.allowed == Some(true)
        && evidence.limit_reached == Some(false)
        && (limit.primary.is_some() || limit.secondary.is_some())
        && slot_matches(evidence.primary, &limit.primary)
        && slot_matches(evidence.secondary, &limit.secondary)
}

fn quantity_credits(value: &str) -> Result<Quantity, CodexReportError> {
    let mut parts = value.split('.');
    let whole = parts.next().unwrap_or_default();
    let fraction = parts.next();
    if whole.is_empty()
        || !whole.bytes().all(|value| value.is_ascii_digit())
        || fraction.is_some_and(|value| {
            value.is_empty() || !value.bytes().all(|value| value.is_ascii_digit())
        })
        || parts.next().is_some()
    {
        return Err(CodexReportError::InvalidQuantity);
    }

    Ok(Quantity {
        value: trim_trailing_fraction_zeros(value),
        unit: QuantityUnit::Credits,
    })
}

/// `500.0000000000` → `500`, `12.50` → `12.5`.
fn trim_trailing_fraction_zeros(value: &str) -> String {
    let Some((whole, fraction)) = value.split_once('.') else {
        return value.to_string();
    };
    let trimmed = fraction.trim_end_matches('0');
    if trimmed.is_empty() {
        whole.to_string()
    } else {
        format!("{whole}.{trimmed}")
    }
}

/// A named limit names its windows after itself, so a limit reporting both would label them
/// identically; the shorter window token tells them apart. Only a named limit takes the token —
/// an unnamed one falls back to [`window_label`], which names the window already. The token joins
/// with a space, never ` · `: that separator means family-then-pool to every consumer of a label,
/// and one inside a pool name would cost the Glance its family and the ring picker its pool.
fn plan_allowance(
    rate_limit: &RawRateLimit,
    window_id: &str,
    window: &RawRateLimitWindow,
    both_windows: bool,
) -> Result<AllowanceState, CodexReportError> {
    let status = percent_status(window.used_percent);
    let duration = window.window_duration_mins;
    let label = match rate_limit.limit_name.as_deref() {
        Some(name) => named_limit_label(name, both_windows, duration),
        None => window_label(duration),
    };

    Ok(AllowanceState {
        recovery_requirements: None,
        id: format!(
            "{}-{window_id}",
            rate_limit.limit_id.as_deref().unwrap_or("codex")
        ),
        source: AllowanceSource::Plan,
        label,
        used_percent: window.used_percent,
        used: None,
        limit: None,
        remaining: None,
        unlimited: false,
        window_minutes: duration,
        resets_at: window.resets_at.map(unix_seconds_to_utc).transpose()?,
        status,
    })
}

fn named_limit_label(name: &str, both_windows: bool, duration: Option<u64>) -> String {
    match duration.filter(|_| both_windows).map(window_token) {
        // A name that already says which window it is does not say it twice.
        Some(token) if !name.contains(&token) => format!("{name} {token}"),
        _ => name.to_string(),
    }
}

/// The short form a watch row can carry beside a family name. `5h` and `Weekly` are the ones
/// `WEAR_GLANCE_DESIGN.md` names; the rest shorten the same way, because a token has to exist for
/// every duration or two windows stay indistinguishable.
fn window_token(duration: u64) -> String {
    match duration {
        1_440 => "Daily".to_string(),
        10_080 => "Weekly".to_string(),
        minutes if minutes % 1_440 == 0 => format!("{}d", minutes / 1_440),
        minutes if minutes % 60 == 0 => format!("{}h", minutes / 60),
        minutes => format!("{minutes}m"),
    }
}

fn window_label(duration: Option<u64>) -> String {
    match duration {
        Some(1_440) => "Daily plan".to_string(),
        Some(10_080) => "Weekly plan".to_string(),
        Some(minutes) if minutes % 1_440 == 0 => format!("{}-day plan", minutes / 1_440),
        Some(minutes) if minutes % 60 == 0 => format!("{}-hour plan", minutes / 60),
        Some(minutes) => format!("{minutes}-minute plan"),
        None => "Plan usage".to_string(),
    }
}

fn usage_bucket(bucket: RawUsageBucket) -> Result<UsageBucket, CodexReportError> {
    let end_date = next_date(&bucket.start_date)?;

    Ok(UsageBucket {
        start_at: DateTimeUtc::new(format!("{}T00:00:00Z", bucket.start_date)),
        end_at: DateTimeUtc::new(format!("{end_date}T00:00:00Z")),
        cost: None,
        input_tokens: None,
        output_tokens: None,
        cached_tokens: None,
        total_tokens: Some(bucket.tokens),
        token_total_unavailable: false,
        requests: None,
        model: None,
        project: None,
        user: None,
    })
}

fn next_date(value: &str) -> Result<String, CodexReportError> {
    let mut parts = value.split('-');
    let mut year = parts
        .next()
        .and_then(|part| part.parse::<u32>().ok())
        .ok_or(CodexReportError::InvalidDate)?;
    let mut month = parts
        .next()
        .and_then(|part| part.parse::<u32>().ok())
        .ok_or(CodexReportError::InvalidDate)?;
    let mut day = parts
        .next()
        .and_then(|part| part.parse::<u32>().ok())
        .ok_or(CodexReportError::InvalidDate)?;
    if parts.next().is_some() || !(1..=12).contains(&month) {
        return Err(CodexReportError::InvalidDate);
    }

    let days_in_month = match month {
        2 if is_leap_year(year) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    };
    if day == 0 || day > days_in_month {
        return Err(CodexReportError::InvalidDate);
    }

    if day < days_in_month {
        day += 1;
    } else if month < 12 {
        month += 1;
        day = 1;
    } else {
        year = year.checked_add(1).ok_or(CodexReportError::InvalidDate)?;
        month = 1;
        day = 1;
    }

    Ok(format!("{year:04}-{month:02}-{day:02}"))
}

fn is_leap_year(year: u32) -> bool {
    year % 4 == 0 && (year % 100 != 0 || year % 400 == 0)
}

fn unix_seconds_to_utc(timestamp: i64) -> Result<DateTimeUtc, CodexReportError> {
    let days = timestamp.div_euclid(86_400);
    let seconds = timestamp.rem_euclid(86_400);
    let (year, month, day) = civil_from_days(days).ok_or(CodexReportError::InvalidTimestamp)?;
    let hour = seconds / 3_600;
    let minute = seconds % 3_600 / 60;
    let second = seconds % 60;

    Ok(DateTimeUtc::new(format!(
        "{year:04}-{month:02}-{day:02}T{hour:02}:{minute:02}:{second:02}Z"
    )))
}

fn civil_from_days(days_since_epoch: i64) -> Option<(i64, i64, i64)> {
    let days = days_since_epoch.checked_add(719_468)?;
    let era = if days >= 0 { days } else { days - 146_096 } / 146_097;
    let day_of_era = days - era * 146_097;
    let year_of_era =
        (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
    let mut year = year_of_era + era * 400;
    let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
    let month_prime = (5 * day_of_year + 2) / 153;
    let day = day_of_year - (153 * month_prime + 2) / 5 + 1;
    let month = month_prime + if month_prime < 10 { 3 } else { -9 };
    year += i64::from(month <= 2);

    Some((year, month, day))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawReport {
    generated_at: DateTimeUtc,
    rate_limits: RawRateLimitsResponse,
    usage: RawUsageResponse,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawRateLimitsResponse {
    rate_limits: RawRateLimit,
    rate_limits_by_limit_id: Option<BTreeMap<String, RawRateLimit>>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawRateLimit {
    #[serde(default, deserialize_with = "deserialize_evidence")]
    evidence: Option<BucketEvidence>,
    limit_id: Option<String>,
    limit_name: Option<String>,
    primary: Option<RawRateLimitWindow>,
    secondary: Option<RawRateLimitWindow>,
    credits: Option<RawCredits>,
}

#[derive(Clone, Copy, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
enum SlotState {
    Valid,
    Unavailable,
    Null,
    Omitted,
    Malformed,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct BucketEvidence {
    bucket_id: String,
    allowed: Option<bool>,
    limit_reached: Option<bool>,
    primary: SlotState,
    secondary: SlotState,
    collision: bool,
    loss: bool,
}

fn deserialize_evidence<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<BucketEvidence>, D::Error> {
    let value = serde_json::Value::deserialize(deserializer)?;
    Ok(serde_json::from_value(value).ok())
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawRateLimitWindow {
    used_percent: Option<f64>,
    window_duration_mins: Option<u64>,
    resets_at: Option<i64>,
}

impl RawRateLimitWindow {
    fn is_reported(&self) -> bool {
        self.used_percent.is_some() || self.window_duration_mins.is_some_and(|minutes| minutes > 0)
    }
}

#[derive(Debug, Deserialize)]
struct RawCredits {
    #[serde(default, rename = "hasCredits")]
    has_credits: bool,
    #[serde(default)]
    unlimited: bool,
    balance: Option<String>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawUsageResponse {
    daily_usage_buckets: Option<Vec<RawUsageBucket>>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawUsageBucket {
    start_date: String,
    tokens: u64,
}

#[cfg(test)]
mod tests {
    use super::*;

    const REPORT_FIXTURE: &str = include_str!("../../../../fixtures/providers/codex/report.json");

    /// The shape is a live Pro account: one plan window on the main limit, both on Spark. Every
    /// number is chosen rather than captured — the balance because purchased credits are only
    /// reported when held, the shares and resets so ordering has something to order.
    const TWO_LIMITS_FIXTURE: &str =
        include_str!("../../../../fixtures/providers/codex/report_two_limits.json");

    #[test]
    fn qualifies_reported_root_shapes_without_claiming_spark_or_feature_entitlements() {
        let report: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../fixtures/providers/codex/recovery_report.json"
        ))
        .unwrap();
        let parse = |value: &serde_json::Value| {
            codex_provider_snapshot_from_report_json(&value.to_string())
                .unwrap()
                .provider_snapshot
                .allowances
        };
        let allowances = parse(&report);
        let requirements = allowances[0].recovery_requirements.as_ref().unwrap();
        assert!(requirements.complete);
        assert_eq!(
            requirements.allowance_ids,
            ["codex-primary", "codex-secondary"]
        );
        let spark = allowances
            .iter()
            .find(|a| a.id == "spark-primary")
            .unwrap()
            .recovery_requirements
            .as_ref()
            .unwrap();
        assert!(!spark.complete);
        assert_eq!(spark.allowance_ids, ["spark-primary", "spark-secondary"]);

        let mut legacy = report.clone();
        legacy["rateLimits"]
            .as_object_mut()
            .unwrap()
            .remove("rateLimitsByLimitId");
        assert!(
            parse(&legacy)[0]
                .recovery_requirements
                .as_ref()
                .unwrap()
                .complete
        );
        let singleton: serde_json::Value = serde_json::from_str(include_str!(
            "../../../../fixtures/providers/codex/recovery_singleton_report.json"
        ))
        .unwrap();
        let single = parse(&singleton);
        assert!(single[0].recovery_requirements.as_ref().unwrap().complete);
        assert_eq!(
            single[0]
                .recovery_requirements
                .as_ref()
                .unwrap()
                .allowance_ids,
            ["codex-primary"]
        );
        let mut missing_reading = singleton.clone();
        missing_reading["rateLimits"]["rateLimits"]["primary"]["usedPercent"] =
            serde_json::Value::Null;
        missing_reading["rateLimits"]["rateLimits"]["evidence"]["primary"] =
            serde_json::json!("unavailable");
        let unavailable = &parse(&missing_reading)[0];
        assert_eq!(unavailable.id, single[0].id);
        assert_eq!(unavailable.label, single[0].label);
        assert_eq!(unavailable.used_percent, None);
        assert_eq!(unavailable.status, ProviderStatus::Unknown);
        assert!(!unavailable.recovery_requirements.as_ref().unwrap().complete);
        missing_reading["rateLimits"]["rateLimits"]["primary"] = serde_json::json!({});
        assert!(parse(&missing_reading)
            .iter()
            .all(|allowance| allowance.id != single[0].id));
        for (field, value) in [
            ("secondary", serde_json::json!("omitted")),
            ("secondary", serde_json::json!("malformed")),
            ("loss", serde_json::json!(true)),
            ("collision", serde_json::json!(true)),
            ("allowed", serde_json::json!(false)),
            ("allowed", serde_json::json!("true")),
            ("limitReached", serde_json::json!(true)),
        ] {
            let mut invalid = singleton.clone();
            invalid["rateLimits"]["rateLimits"]["primary"]["usedPercent"] = serde_json::json!(0);
            invalid["rateLimits"]["rateLimits"]["evidence"][field] = value;
            assert!(
                !parse(&invalid)[0]
                    .recovery_requirements
                    .as_ref()
                    .unwrap()
                    .complete,
                "{field}"
            );
        }
        // Existing lossy reports preserve display and pair context, never qualification.
        let lossy = codex_provider_snapshot_from_report_json(TWO_LIMITS_FIXTURE).unwrap();
        assert!(lossy
            .provider_snapshot
            .allowances
            .iter()
            .filter(|a| a.source == AllowanceSource::Plan)
            .all(|a| !a.recovery_requirements.as_ref().unwrap().complete));
    }

    #[test]
    fn trims_trailing_zeros_from_credit_balance() {
        assert_eq!(trim_trailing_fraction_zeros("500.0000000000"), "500");
        assert_eq!(trim_trailing_fraction_zeros("12.50"), "12.5");
        assert_eq!(trim_trailing_fraction_zeros("12.5"), "12.5");
        assert_eq!(trim_trailing_fraction_zeros("100"), "100");
    }

    #[test]
    fn normalizes_plan_and_purchased_consumption() {
        let report = codex_provider_snapshot_from_report_json(REPORT_FIXTURE)
            .expect("normalize Codex account report");
        let snapshot = report.provider_snapshot;

        assert_eq!(
            snapshot.source.provider().legacy_provider(),
            ProviderKind::Codex
        );
        assert_eq!(snapshot.status, ProviderStatus::Warning);
        assert_eq!(snapshot.allowances.len(), 2);
        assert_eq!(snapshot.allowances[0].source, AllowanceSource::Plan);
        assert_eq!(snapshot.allowances[0].used_percent, Some(84.0));
        assert_eq!(
            snapshot.allowances[0].resets_at,
            Some(DateTimeUtc::from("2026-07-26T09:55:37Z"))
        );
        assert_eq!(snapshot.allowances[1].source, AllowanceSource::Purchased);
        assert_eq!(
            snapshot.allowances[1].remaining,
            Some(Quantity {
                value: "500".to_string(),
                unit: QuantityUnit::Credits,
            })
        );
        assert_eq!(snapshot.buckets[1].total_tokens, Some(4_200_000));
    }

    #[test]
    fn normalizes_every_limit_the_report_carries() {
        let report = codex_provider_snapshot_from_report_json(TWO_LIMITS_FIXTURE)
            .expect("normalize Codex account report");
        let ids = report
            .provider_snapshot
            .allowances
            .iter()
            .map(|allowance| allowance.id.as_str())
            .collect::<Vec<_>>();

        // Both limits bring their own windows, and the credits sitting once at the root of the
        // response stay one record: more limits must not mean more of them.
        assert_eq!(
            ids,
            [
                "codex-primary",
                "spark-primary",
                "spark-secondary",
                "codex-purchased-credits"
            ]
        );
    }

    fn plan_labels(report_json: &str) -> Vec<String> {
        codex_provider_snapshot_from_report_json(report_json)
            .expect("normalize Codex account report")
            .provider_snapshot
            .allowances
            .iter()
            .filter(|allowance| allowance.source == AllowanceSource::Plan)
            .map(|allowance| allowance.label.clone())
            .collect()
    }

    #[test]
    fn tells_two_windows_of_one_named_limit_apart() {
        assert_eq!(
            plan_labels(TWO_LIMITS_FIXTURE),
            ["Weekly plan", "Spark 5h", "Spark Weekly"]
        );
    }

    #[test]
    fn leaves_a_named_limit_reporting_one_window_alone() {
        // `report.json` would not prove this: its name already contains its own token, so the
        // containment rule would suppress the token anyway and hide a missing check here. This
        // limit's name shares nothing with `Weekly`.
        let report_json =
            TWO_LIMITS_FIXTURE.replace("\"limitName\": null", "\"limitName\": \"Plan\"");

        assert_eq!(
            plan_labels(&report_json),
            ["Plan", "Spark 5h", "Spark Weekly"]
        );
    }

    #[test]
    fn keeps_the_family_separator_out_of_a_label() {
        // ` · ` means family-then-pool wherever a label is read, so one inside a pool name costs
        // the Glance row its family and the ring picker its pool — both silently.
        let labels = plan_labels(TWO_LIMITS_FIXTURE);
        assert!(
            labels.iter().all(|label| !label.contains(" · ")),
            "a plan label carries the family separator: {labels:?}"
        );
    }

    #[test]
    fn leaves_an_unnamed_limit_to_its_window_labels() {
        let report_json =
            TWO_LIMITS_FIXTURE.replace("\"limitName\": \"Spark\"", "\"limitName\": null");

        // The live client sends no limit name while normalizing both windows, so this pairing is
        // what real accounts hit; the locked `Codex · Weekly plan` row must survive it untouched.
        assert_eq!(
            plan_labels(&report_json),
            ["Weekly plan", "5-hour plan", "Weekly plan"]
        );
    }

    #[test]
    fn does_not_repeat_a_name_that_already_says_the_window() {
        let report_json = TWO_LIMITS_FIXTURE
            .replace("\"limitName\": \"Spark\"", "\"limitName\": \"Weekly plan\"");

        assert_eq!(
            plan_labels(&report_json),
            ["Weekly plan", "Weekly plan 5h", "Weekly plan"]
        );
    }

    #[test]
    fn advances_daily_bucket_dates_across_boundaries() {
        assert_eq!(next_date("2024-02-28").unwrap(), "2024-02-29");
        assert_eq!(next_date("2026-02-28").unwrap(), "2026-03-01");
        assert_eq!(next_date("2026-12-31").unwrap(), "2027-01-01");
    }

    #[test]
    fn omits_unavailable_purchased_credits() {
        let report_json = REPORT_FIXTURE.replace("\"hasCredits\": true", "\"hasCredits\": false");
        let report = codex_provider_snapshot_from_report_json(&report_json)
            .expect("normalize Codex account report");

        assert_eq!(report.provider_snapshot.allowances.len(), 1);
        assert_eq!(
            report.provider_snapshot.allowances[0].source,
            AllowanceSource::Plan
        );
    }

    #[test]
    fn preserves_unlimited_purchased_credits() {
        let report_json = REPORT_FIXTURE
            .replace("\"unlimited\": false", "\"unlimited\": true")
            .replace("\"balance\": \"500\"", "\"balance\": null");
        let report = codex_provider_snapshot_from_report_json(&report_json)
            .expect("normalize unlimited Codex credits");
        let allowance = &report.provider_snapshot.allowances[1];

        assert!(allowance.unlimited);
        assert_eq!(allowance.remaining, None);
        assert_eq!(
            serde_json::to_value(&report.provider_snapshot)
                .expect("serialize Codex provider snapshot")["allowances"][1]["unlimited"],
            true
        );
    }
}
