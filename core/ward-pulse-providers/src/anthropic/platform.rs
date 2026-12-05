//! Anthropic organization Usage & Cost Admin API normalization.

#[cfg(test)]
use ward_pulse_core::model::ProviderKind;

use std::collections::BTreeMap;
use std::error::Error as StdError;
use std::fmt;

use serde::Deserialize;
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    BudgetPeriod, ModelUsage, Money, ProviderConnectionId, ProviderSnapshot, ProviderSource,
    ProviderStatus, UsageBucket,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: true,
    supports_tokens: true,
    supports_requests: false,
    supports_credits: false,
    supports_prepaid_wallet: false,
    phone_daily_count_allowance_id: None,
    supports_plan_allowances: false,
    plan_allowance_ids: &[],
    purchased_allowance_ids: &[],
    purchased_allowance: PurchasedAllowance::None,
    usage_buckets: BucketCapabilities::DAILY_AND_HOURLY,
    cost_buckets: BucketCapabilities::DAILY,
    supports_usage_model_breakdown: true,
    supports_dated_model_history: false,
    supports_cost_model_breakdown: false,
    supports_workspace_breakdown: true,
    supports_active_agents: false,
    budget_periods: &[BudgetPeriod::Week, BudgetPeriod::Month],
    budget_spend_coverage: BudgetSpendCoverage::CompletedDays,
};

#[derive(Clone, Debug, PartialEq)]
pub struct AnthropicReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum AnthropicReportError {
    ReportJson(serde_json::Error),
    UsageJson(serde_json::Error),
    CostsJson(serde_json::Error),
    InvalidCurrency(String),
    InvalidAmount,
    InvalidTimestamp,
    NumericOverflow,
}

impl fmt::Display for AnthropicReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::ReportJson(error) => write!(
                formatter,
                "invalid Anthropic report JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::UsageJson(error) => write!(
                formatter,
                "invalid Anthropic usage JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::CostsJson(error) => write!(
                formatter,
                "invalid Anthropic costs JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidCurrency(_) => formatter.write_str("invalid Anthropic cost currency"),
            Self::InvalidAmount => formatter.write_str("invalid Anthropic cost amount"),
            Self::InvalidTimestamp => formatter.write_str("invalid Anthropic report timestamp"),
            Self::NumericOverflow => formatter.write_str("Anthropic report value overflow"),
        }
    }
}

impl StdError for AnthropicReportError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        match self {
            Self::ReportJson(error) | Self::UsageJson(error) | Self::CostsJson(error) => {
                Some(error)
            }
            Self::InvalidCurrency(_)
            | Self::InvalidAmount
            | Self::InvalidTimestamp
            | Self::NumericOverflow => None,
        }
    }
}

/// Normalizes sanitized Anthropic Admin API usage and cost pages.
pub fn anthropic_provider_snapshot_from_report_json(
    report_json: &str,
) -> Result<AnthropicReportSnapshot, AnthropicReportError> {
    let report: RawReport =
        serde_json::from_str(report_json).map_err(AnthropicReportError::ReportJson)?;
    let report_start =
        utc_micros(report.week_start.as_str())?.min(utc_micros(report.month_start.as_str())?);
    // The cost report never returns the in-progress UTC day, so a completed-days
    // source counts spend through the last UTC midnight of the capture.
    let coverage_end = match CAPABILITIES.budget_spend_coverage {
        BudgetSpendCoverage::CompletedDays => Some(utc_day_start(&report.generated_at)?),
        BudgetSpendCoverage::CurrentDay => None,
    };
    // Periods require every day before the advertised cutoff. Cost days are still
    // fenced by the private capture, so a capture before that cutoff leaves the
    // missing days, and the affected spend, unknown.
    let required_end_micros = match &coverage_end {
        Some(end) => utc_micros(end.as_str())?,
        None => report.captured_end_micros,
    };
    let cost_end_micros = required_end_micros.min(report.captured_end_micros);
    let mut usage_by_bucket = BTreeMap::<DateTimeUtc, (DateTimeUtc, UsageTotals)>::new();
    let mut model_breakdown = BTreeMap::<String, UsageTotals>::new();

    for page_json in &report.usage_pages {
        let page: RawUsagePage =
            serde_json::from_str(page_json).map_err(AnthropicReportError::UsageJson)?;
        for bucket in &page.data {
            let day_start = utc_day_start(&bucket.starting_at)?;
            let bucket_end = utc_timestamp(bucket.ending_at.as_str())?;
            let (end, totals) = usage_by_bucket
                .entry(day_start)
                .or_insert_with(|| (bucket_end.clone(), UsageTotals::default()));
            *end = end.clone().max(bucket_end);
            for result in &bucket.results {
                totals.add(result);
                if let Some(model) = result.model.as_deref() {
                    model_breakdown
                        .entry(model.to_string())
                        .or_default()
                        .add(result);
                }
            }
        }
    }

    let mut cost_by_bucket = BTreeMap::<DateTimeUtc, (DateTimeUtc, Option<DecimalCents>)>::new();
    for page_json in &report.cost_pages {
        let page: RawCostPage =
            serde_json::from_str(page_json).map_err(AnthropicReportError::CostsJson)?;
        for bucket in &page.data {
            let start = utc_timestamp(bucket.starting_at.as_str())?;
            let start_micros = utc_micros(start.as_str())?;
            if start_micros < report_start || start_micros >= cost_end_micros {
                continue;
            }
            let mut bucket_cents = DecimalCents::default();
            let mut complete = true;
            for result in &bucket.results {
                if let Some(currency) = result.currency.as_deref() {
                    normalize_currency(currency)?;
                }
                if let Some(amount) = result.amount.as_deref() {
                    bucket_cents = bucket_cents.checked_add(cents_from_decimal(amount)?)?;
                } else {
                    complete = false;
                }
            }
            let bucket_end = utc_timestamp(bucket.ending_at.as_str())?;
            let (end, entry) = cost_by_bucket
                .entry(start)
                .or_insert_with(|| (bucket_end.clone(), Some(DecimalCents::default())));
            *end = end.clone().max(bucket_end);
            *entry = match (entry.take(), complete.then_some(bucket_cents)) {
                (Some(total), Some(cents)) => Some(total.checked_add(cents)?),
                _ => None,
            };
        }
    }

    let buckets = merge_buckets(&usage_by_bucket, &cost_by_bucket)?;
    let model_breakdown = model_breakdown
        .into_iter()
        .map(|(model, totals)| ModelUsage {
            model,
            cost: None,
            input_tokens: Some(totals.input_tokens),
            output_tokens: Some(totals.output_tokens),
            requests: None,
        })
        .collect();

    let budget = |period, start| {
        if CAPABILITIES.budget_periods.contains(&period) {
            budget_for(period, start, required_end_micros, &cost_by_bucket)
        } else {
            Ok(calculate_budget_state(period, None, None, None))
        }
    };
    let today = budget(BudgetPeriod::Today, &report.today_start)?;
    let week = budget(BudgetPeriod::Week, &report.week_start)?;
    let month = budget(BudgetPeriod::Month, &report.month_start)?;

    Ok(AnthropicReportSnapshot {
        generated_at: report.generated_at.clone(),
        provider_snapshot: ProviderSnapshot {
            account_id: report.account_id,
            source: ProviderSource::connection(ProviderConnectionId::AnthropicPlatform),
            history_owner: None,
            status: ProviderStatus::Ok,
            today,
            week,
            month,
            budget_coverage_end_exclusive: coverage_end,
            usage_coverage: None,
            api_funds_available: None,
            credits: Vec::new(),
            allowances: Vec::new(),
            buckets,
            model_breakdown,
            last_successful_sync_at: Some(report.generated_at),
            last_error: None,
        },
    })
}

fn budget_for(
    period: BudgetPeriod,
    start: &DateTimeUtc,
    end_micros: i64,
    costs: &BTreeMap<DateTimeUtc, (DateTimeUtc, Option<DecimalCents>)>,
) -> Result<ward_pulse_core::model::BudgetState, AnthropicReportError> {
    let start_micros = utc_micros(start.as_str())?;
    let mut expected_day = start_micros;
    let mut total = DecimalCents::default();
    let mut complete = start_micros < end_micros;
    for (start, (_, cost)) in costs {
        let day = utc_micros(start.as_str())?;
        if day < start_micros || day >= end_micros {
            continue;
        }
        let Some(cents) = cost.as_ref().filter(|_| day == expected_day) else {
            complete = false;
            break;
        };
        total = total.checked_add(cents.clone())?;
        expected_day += 86_400_000_000;
    }
    let spent = if complete && expected_day >= end_micros {
        Some(Money::minor_units(total.rounded()?, "USD"))
    } else {
        None
    };
    Ok(calculate_budget_state(period, spent, None, None))
}

fn utc_timestamp(value: &str) -> Result<DateTimeUtc, AnthropicReportError> {
    super::plan::parse_timestamp(value).map_err(|_| AnthropicReportError::InvalidTimestamp)
}

/// The UTC midnight that starts the day containing `value`.
fn utc_day_start(value: &DateTimeUtc) -> Result<DateTimeUtc, AnthropicReportError> {
    let stamp = utc_timestamp(value.as_str())?;
    Ok(DateTimeUtc::new(format!(
        "{}T00:00:00Z",
        &stamp.as_str()[..10]
    )))
}

/// Gregorian day arithmetic; the existing Claude parser validates and normalizes UTC first.
fn utc_micros(value: &str) -> Result<i64, AnthropicReportError> {
    let stamp = utc_timestamp(value)?;
    let value = stamp.as_str();
    let number = |range: std::ops::Range<usize>| {
        value[range]
            .parse::<i64>()
            .map_err(|_| AnthropicReportError::InvalidTimestamp)
    };
    let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
    let year = year - i64::from(month <= 2);
    let era = year.div_euclid(400);
    let year_of_era = year - era * 400;
    let month = month + if month > 2 { -3 } else { 9 };
    let days = era * 146_097 + year_of_era * 365 + year_of_era / 4 - year_of_era / 100
        + (153 * month + 2) / 5
        + day
        - 1
        - 719_468;
    Ok(
        (days * 86_400 + number(11..13)? * 3_600 + number(14..16)? * 60 + number(17..19)?)
            * 1_000_000,
    )
}

fn merge_buckets(
    usage: &BTreeMap<DateTimeUtc, (DateTimeUtc, UsageTotals)>,
    costs: &BTreeMap<DateTimeUtc, (DateTimeUtc, Option<DecimalCents>)>,
) -> Result<Vec<UsageBucket>, AnthropicReportError> {
    let mut keys: Vec<_> = usage.keys().cloned().chain(costs.keys().cloned()).collect();
    keys.sort();
    keys.dedup();

    keys.into_iter()
        .map(|start| {
            let usage = usage.get(&start);
            let cost = costs.get(&start);
            let end = usage
                .map(|(end, _)| end)
                .into_iter()
                .chain(cost.map(|(end, _)| end))
                .max()
                .expect("day has usage or cost")
                .clone();
            let totals = usage.map(|(_, totals)| *totals);
            Ok(UsageBucket {
                start_at: start,
                end_at: end,
                cost: cost
                    .and_then(|(_, cents)| cents.as_ref())
                    .map(|value| {
                        value
                            .rounded()
                            .map(|minor| Money::minor_units(minor, "USD"))
                    })
                    .transpose()?,
                input_tokens: totals.map(|value| value.input_tokens),
                output_tokens: totals.map(|value| value.output_tokens),
                cached_tokens: totals.map(|value| value.cached_tokens),
                total_tokens: totals.map(|value| {
                    value
                        .input_tokens
                        .saturating_add(value.output_tokens)
                        .saturating_add(value.cached_tokens)
                }),
                token_total_unavailable: false,
                requests: None,
                model: None,
                project: None,
                user: None,
            })
        })
        .collect()
}

/// Exact signed cents, retaining all supplied fractional digits until an output is rounded.
#[derive(Clone, Debug, Default)]
struct DecimalCents {
    negative: bool,
    whole: i128,
    fraction: Vec<u8>,
}

impl DecimalCents {
    fn checked_add(mut self, mut other: Self) -> Result<Self, AnthropicReportError> {
        let precision = self.fraction.len().max(other.fraction.len());
        self.fraction.resize(precision, 0);
        other.fraction.resize(precision, 0);
        if self.negative == other.negative {
            let mut carry = 0;
            for (left, right) in self.fraction.iter_mut().zip(&other.fraction).rev() {
                let sum = *left + *right + carry;
                *left = sum % 10;
                carry = sum / 10;
            }
            // Each operand rounds into i64, so their magnitudes fit comfortably in i128.
            self.whole += other.whole + i128::from(carry);
        } else {
            if (self.whole, &self.fraction) < (other.whole, &other.fraction) {
                std::mem::swap(&mut self, &mut other);
            }
            let mut borrow = 0;
            for (left, right) in self.fraction.iter_mut().zip(&other.fraction).rev() {
                let difference = 10 + *left - *right - borrow;
                *left = difference % 10;
                borrow = u8::from(difference < 10);
            }
            self.whole -= other.whole + i128::from(borrow);
        }
        self.rounded()?;
        Ok(self)
    }

    fn rounded(&self) -> Result<i64, AnthropicReportError> {
        let round_up = self.fraction.first().is_some_and(|digit| *digit >= 5);
        let magnitude = self.whole + i128::from(round_up);
        let value = if self.negative { -magnitude } else { magnitude };
        i64::try_from(value).map_err(|_| AnthropicReportError::NumericOverflow)
    }
}

/// Anthropic cost amounts are decimal strings in lowest currency units (cents).
fn cents_from_decimal(source: &str) -> Result<DecimalCents, AnthropicReportError> {
    let (integer, fraction) = source.split_once('.').unwrap_or((source, ""));
    if !fraction.bytes().all(|digit| digit.is_ascii_digit()) {
        return Err(AnthropicReportError::InvalidAmount);
    }
    let whole: i64 = integer
        .parse()
        .map_err(|_| AnthropicReportError::InvalidAmount)?;
    let cents = DecimalCents {
        negative: integer.starts_with('-'),
        whole: i128::from(whole).abs(),
        fraction: fraction.bytes().map(|digit| digit - b'0').collect(),
    };
    cents.rounded()?;
    Ok(cents)
}

fn normalize_currency(currency: &str) -> Result<(), AnthropicReportError> {
    if currency.eq_ignore_ascii_case("usd") {
        Ok(())
    } else {
        Err(AnthropicReportError::InvalidCurrency(currency.to_string()))
    }
}

#[derive(Clone, Copy, Debug, Default)]
struct UsageTotals {
    input_tokens: u64,
    output_tokens: u64,
    cached_tokens: u64,
}

impl UsageTotals {
    fn add(&mut self, result: &RawUsageResult) {
        let cache_creation = result
            .cache_creation
            .as_ref()
            .map(|value| {
                value
                    .ephemeral_1h_input_tokens
                    .saturating_add(value.ephemeral_5m_input_tokens)
            })
            .unwrap_or(0);
        self.input_tokens = self
            .input_tokens
            .saturating_add(result.uncached_input_tokens);
        self.output_tokens = self.output_tokens.saturating_add(result.output_tokens);
        self.cached_tokens = self
            .cached_tokens
            .saturating_add(result.cache_read_input_tokens)
            .saturating_add(cache_creation);
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawReport {
    account_id: String,
    generated_at: DateTimeUtc,
    captured_end_micros: i64,
    today_start: DateTimeUtc,
    week_start: DateTimeUtc,
    month_start: DateTimeUtc,
    usage_pages: Vec<String>,
    cost_pages: Vec<String>,
}

#[derive(Debug, Deserialize)]
struct RawUsagePage {
    data: Vec<RawUsageBucket>,
}

#[derive(Debug, Deserialize)]
struct RawUsageBucket {
    starting_at: DateTimeUtc,
    ending_at: DateTimeUtc,
    results: Vec<RawUsageResult>,
}

#[derive(Debug, Deserialize)]
struct RawUsageResult {
    #[serde(default)]
    uncached_input_tokens: u64,
    #[serde(default)]
    output_tokens: u64,
    #[serde(default)]
    cache_read_input_tokens: u64,
    #[serde(default)]
    cache_creation: Option<RawCacheCreation>,
    #[serde(default)]
    model: Option<String>,
}

#[derive(Debug, Deserialize)]
struct RawCacheCreation {
    #[serde(default)]
    ephemeral_1h_input_tokens: u64,
    #[serde(default)]
    ephemeral_5m_input_tokens: u64,
}

#[derive(Debug, Deserialize)]
struct RawCostPage {
    data: Vec<RawCostBucket>,
}

#[derive(Debug, Deserialize)]
struct RawCostBucket {
    starting_at: DateTimeUtc,
    ending_at: DateTimeUtc,
    results: Vec<RawCostResult>,
}

#[derive(Debug, Deserialize)]
struct RawCostResult {
    #[serde(default)]
    amount: Option<String>,
    #[serde(default)]
    currency: Option<String>,
}

#[cfg(test)]
mod tests {
    use super::*;

    fn zero_cost_days(first: u8, last: u8) -> serde_json::Value {
        serde_json::json!({"data": (first..=last).map(|day| {
            let end = if day == 31 {
                "2026-08-01T00:00:00Z".to_string()
            } else {
                format!("2026-07-{:02}T00:00:00Z", day + 1)
            };
            serde_json::json!({
                "starting_at": format!("2026-07-{day:02}T00:00:00Z"),
                "ending_at": end,
                "results": []
            })
        }).collect::<Vec<_>>()})
    }

    #[test]
    fn normalizes_usage_and_cost_pages() {
        let usage = include_str!("../../../../fixtures/providers/claude/usage_report.json");
        let costs = include_str!("../../../../fixtures/providers/claude/cost_report.json");
        let report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T12:00:00Z",
            "capturedEndMicros": 1_784_462_400_000_000_i64,
            "todayStart": "2026-07-19T00:00:00Z",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [usage],
            "costPages": [zero_cost_days(1, 16).to_string(), costs]
        })
        .to_string();

        let snapshot =
            anthropic_provider_snapshot_from_report_json(&report).expect("normalize Anthropic");
        assert_eq!(
            snapshot
                .provider_snapshot
                .source
                .provider()
                .legacy_provider(),
            ProviderKind::Claude
        );
        // Week and Month need no current-day bucket; Today is never declared.
        assert_eq!(snapshot.provider_snapshot.today.spent, None);
        assert_eq!(
            snapshot.provider_snapshot.week.spent,
            Some(Money::minor_units(124, "USD"))
        );
        assert_eq!(
            snapshot.provider_snapshot.month.spent,
            snapshot.provider_snapshot.week.spent
        );
        assert!(!snapshot.provider_snapshot.buckets.is_empty());
    }

    #[test]
    fn coalesces_current_day_minutes_without_inventing_cost_or_future_coverage() {
        let usage = serde_json::json!({
            "data": [{
                "starting_at": "2026-07-18T00:00:00Z",
                "ending_at": "2026-07-19T00:00:00Z",
                "results": [{
                    "uncached_input_tokens": 10,
                    "output_tokens": 5,
                    "cache_read_input_tokens": 3,
                    "model": "model-a"
                }]
            }, {
                "starting_at": "2026-07-19T00:00:00Z",
                "ending_at": "2026-07-19T00:01:00Z",
                "results": [{
                    "uncached_input_tokens": 7,
                    "output_tokens": 2,
                    "cache_read_input_tokens": 3,
                    "cache_creation": {
                        "ephemeral_1h_input_tokens": 4,
                        "ephemeral_5m_input_tokens": 5
                    },
                    "model": "model-a"
                }]
            }]
        })
        .to_string();
        let next_usage = serde_json::json!({
            "data": [{
                "starting_at": "2026-07-19T00:01:00Z",
                "ending_at": "2026-07-19T00:02:00Z",
                "results": [{
                    "uncached_input_tokens": 11,
                    "output_tokens": 3,
                    "cache_read_input_tokens": 4,
                    "model": "model-a"
                }, {
                    "uncached_input_tokens": 2,
                    "output_tokens": 1,
                    "model": "model-b"
                }]
            }]
        })
        .to_string();
        let costs = serde_json::json!({
            "data": [{
                "starting_at": "2026-07-18T00:00:00Z",
                "ending_at": "2026-07-19T00:00:00Z",
                "results": [{"amount": "25", "currency": "usd"}]
            }, {
                "starting_at": "2026-07-19T00:00:00Z",
                "ending_at": "2026-07-20T00:00:00Z",
                "results": [{"amount": "79", "currency": "usd"}]
            }]
        })
        .to_string();
        let report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T00:02:30Z",
            "capturedEndMicros": 1_784_419_350_000_000_i64,
            "todayStart": "2026-07-19T00:00:00Z",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [usage, next_usage],
            "costPages": [costs]
        })
        .to_string();

        let provider = anthropic_provider_snapshot_from_report_json(&report)
            .expect("normalize daily and minute usage")
            .provider_snapshot;

        assert_eq!(provider.buckets.len(), 2);
        let historical = &provider.buckets[0];
        assert_eq!(historical.cost, Some(Money::minor_units(25, "USD")));
        assert_eq!(historical.total_tokens, Some(18));
        let current = &provider.buckets[1];
        assert_eq!(historical.end_at, current.start_at);
        assert_eq!(current.start_at.as_str(), "2026-07-19T00:00:00Z");
        assert_eq!(current.end_at.as_str(), "2026-07-19T00:02:00Z");
        assert_eq!(current.input_tokens, Some(20));
        assert_eq!(current.output_tokens, Some(6));
        assert_eq!(current.cached_tokens, Some(16));
        assert_eq!(current.total_tokens, Some(42));
        assert_eq!(current.cost, None);
        assert_eq!(provider.today.spent, None);
        assert_eq!(provider.week.spent, None);
        assert_eq!(provider.month.spent, None);
        assert_eq!(provider.model_breakdown.len(), 2);
        assert_eq!(provider.model_breakdown[0].model, "model-a");
        assert_eq!(provider.model_breakdown[0].input_tokens, Some(28));
        assert_eq!(provider.model_breakdown[0].output_tokens, Some(10));
        assert_eq!(provider.model_breakdown[1].model, "model-b");
        assert_eq!(provider.model_breakdown[1].input_tokens, Some(2));
        assert_eq!(provider.model_breakdown[1].output_tokens, Some(1));
    }

    #[test]
    fn reported_zero_is_distinct_from_absent_cost() {
        for results in [serde_json::json!([]), serde_json::json!([{"amount": "0"}])] {
            let usage = serde_json::json!({
                "data": [{
                    "starting_at": "2026-07-18T00:00:00Z",
                    "ending_at": "2026-07-19T00:00:00Z",
                    "results": []
                }]
            })
            .to_string();
            let costs = serde_json::json!({
                "data": [{
                    "starting_at": "2026-07-18T00:00:00Z",
                    "ending_at": "2026-07-19T00:00:00Z",
                    "results": results
                }]
            })
            .to_string();
            let report = serde_json::json!({
                "accountId": "anthropic-local",
                "generatedAt": "2026-07-19T00:00:00Z",
                "capturedEndMicros": 1_784_419_200_000_000_i64,
                "todayStart": "2026-07-19T00:00:00Z",
                "weekStart": "2026-07-13T00:00:00Z",
                "monthStart": "2026-07-01T00:00:00Z",
                "usagePages": [usage],
                "costPages": [zero_cost_days(1, 17).to_string(), costs]
            })
            .to_string();

            let provider = anthropic_provider_snapshot_from_report_json(&report)
                .expect("normalize reported zero")
                .provider_snapshot;

            assert_eq!(provider.buckets.len(), 18);
            assert_eq!(provider.buckets.last().unwrap().total_tokens, Some(0));
            assert_eq!(
                provider.buckets.last().unwrap().cost,
                Some(Money::minor_units(0, "USD"))
            );
            assert_eq!(provider.today.spent, None);
            assert_eq!(provider.week.spent, Some(Money::minor_units(0, "USD")));
            assert_eq!(provider.month.spent, Some(Money::minor_units(0, "USD")));
        }
    }

    /// Anthropic reports whole seconds today and the phone writes period bounds
    /// with milliseconds, which compares correctly by luck. The reverse shape
    /// would not: `…00.000Z` ranks below `…00Z`, so the boundary bucket would
    /// drop out of the total and no longer merge with its twin. Canonicalizing
    /// on the way in removes the luck.
    #[test]
    fn a_boundary_bucket_counts_whatever_shape_the_provider_sends() {
        let costs = serde_json::json!({
            "data": [{
                "starting_at": "2026-07-18T00:00:00.000Z",
                "ending_at": "2026-07-19T00:00:00.000Z",
                "results": [{"amount": "100", "currency": "usd"}]
            }, {
                "starting_at": "2026-07-18T00:00:00Z",
                "ending_at": "2026-07-19T00:00:00Z",
                "results": [{"amount": "40", "currency": "usd"}]
            }]
        })
        .to_string();
        let report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T12:00:00Z",
            "capturedEndMicros": 1_784_462_400_000_000_i64,
            "todayStart": "2026-07-19T00:00:00Z",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [],
            "costPages": [zero_cost_days(13, 17).to_string(), costs]
        })
        .to_string();

        let snapshot =
            anthropic_provider_snapshot_from_report_json(&report).expect("normalize Anthropic");

        // Both shapes name the same instant, so they are one bucket, summed once.
        assert_eq!(
            snapshot.provider_snapshot.week.spent,
            Some(Money::minor_units(140, "USD"))
        );
        assert_eq!(snapshot.provider_snapshot.buckets.len(), 6);
        assert_eq!(
            snapshot.provider_snapshot.buckets[5].start_at.as_str(),
            "2026-07-18T00:00:00Z"
        );
    }

    #[test]
    fn rounds_costs_after_aggregation() {
        for (previous_day, last_day, expected_previous, expected_last) in [
            (
                serde_json::json!([]),
                serde_json::json!([{"amount": "45.49"}, {"amount": "78.49"}]),
                0,
                124,
            ),
            (
                serde_json::json!([{"amount": "45.49"}]),
                serde_json::json!([{"amount": "78.49"}]),
                45,
                78,
            ),
        ] {
            let mut costs = zero_cost_days(1, 18);
            costs["data"][16]["results"] = previous_day;
            costs["data"][17]["results"] = last_day;
            let report = serde_json::json!({
                "accountId": "anthropic-local",
                "generatedAt": "2026-07-19T12:00:00Z",
                "capturedEndMicros": 1_784_462_400_000_000_i64,
                "todayStart": "2026-07-19T00:00:00Z",
                "weekStart": "2026-07-13T00:00:00Z",
                "monthStart": "2026-07-01T00:00:00Z",
                "usagePages": [],
                "costPages": [costs.to_string()]
            });
            let account = anthropic_provider_snapshot_from_report_json(&report.to_string())
                .unwrap()
                .provider_snapshot;
            assert_eq!(
                account.buckets[16].cost,
                Some(Money::minor_units(expected_previous, "USD"))
            );
            assert_eq!(
                account.buckets[17].cost,
                Some(Money::minor_units(expected_last, "USD"))
            );
            assert_eq!(account.week.spent, Some(Money::minor_units(124, "USD")));
            assert_eq!(account.month.spent, Some(Money::minor_units(124, "USD")));
        }
    }

    #[test]
    fn rounds_costs_after_repeated_buckets_and_pages() {
        let mut costs = zero_cost_days(1, 18);
        costs["data"][17]["results"] = serde_json::json!([{"amount": "0.1"}, {"amount": "0.1"}]);
        let mut repeated = costs["data"][17].clone();
        repeated["results"] = serde_json::json!([{"amount": "0.1"}]);
        costs["data"].as_array_mut().unwrap().push(repeated);
        let mut next_page = zero_cost_days(18, 18);
        next_page["data"][0]["results"] = serde_json::json!([{"amount": "0.1"}, {"amount": "0.1"}]);
        let report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T12:00:00Z",
            "capturedEndMicros": 1_784_462_400_000_000_i64,
            "todayStart": "2026-07-19T00:00:00Z",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [],
            "costPages": [costs.to_string(), next_page.to_string()]
        });
        let account = anthropic_provider_snapshot_from_report_json(&report.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(account.buckets.len(), 18);
        assert_eq!(account.buckets[17].cost, Some(Money::minor_units(1, "USD")));
        assert_eq!(account.week.spent, Some(Money::minor_units(1, "USD")));
        assert_eq!(account.month.spent, Some(Money::minor_units(1, "USD")));
    }

    #[test]
    fn rounds_cent_amounts() {
        for (source, expected) in [
            ("123.45", 123),
            ("123.78912", 124),
            ("123.5", 124),
            ("-123.5", -124),
            ("+0.5", 1),
            ("-0.5", -1),
            ("-0.49", 0),
            ("1.", 1),
            ("9223372036854775807.49", i64::MAX),
            ("-9223372036854775808", i64::MIN),
            ("-9223372036854775808.49", i64::MIN),
        ] {
            assert_eq!(
                cents_from_decimal(source).unwrap().rounded().unwrap(),
                expected,
                "{source}"
            );
        }
        for source in [
            "12.3x",
            "",
            ".5",
            "9223372036854775808",
            "-9223372036854775809",
        ] {
            assert!(matches!(
                cents_from_decimal(source),
                Err(AnthropicReportError::InvalidAmount)
            ));
        }
        for source in [
            "9223372036854775807.9",
            "9223372036854775807.5",
            "-9223372036854775808.5",
        ] {
            assert!(matches!(
                cents_from_decimal(source),
                Err(AnthropicReportError::NumericOverflow)
            ));
        }
    }

    #[test]
    fn adds_exact_signed_cent_amounts() {
        for (left, right, expected) in [
            ("1.005", "-0.51", 0),
            ("-1.005", "0.51", 0),
            ("-0.51", "1.01", 1),
            ("0.51", "-1.01", -1),
            ("-0.5", "0.5", 0),
            ("9223372036854775807", "0.49", i64::MAX),
            ("-9223372036854775808", "-0.49", i64::MIN),
        ] {
            let total = cents_from_decimal(left)
                .unwrap()
                .checked_add(cents_from_decimal(right).unwrap())
                .unwrap();
            assert_eq!(total.rounded().unwrap(), expected, "{left} + {right}");
        }
        for (sign, expected) in [("", 1), ("-", -1)] {
            let left = format!("{sign}0.4{}", "9".repeat(80));
            let right = format!("{sign}0.{}1", "0".repeat(80));
            let total = cents_from_decimal(&left)
                .unwrap()
                .checked_add(cents_from_decimal(&right).unwrap())
                .unwrap();
            assert_eq!(total.rounded().unwrap(), expected);
        }
    }

    #[test]
    fn checks_cost_addition_within_and_across_days() {
        for (first, increment, cancellation) in [
            ("9223372036854775807", "1", "-1"),
            ("-9223372036854775808", "-1", "1"),
            ("9223372036854775807.4", "0.1", "-0.1"),
            ("-9223372036854775808.4", "-0.1", "0.1"),
        ] {
            for aggregation in ["results", "pages", "days"] {
                let mut costs = zero_cost_days(1, 18);
                costs["data"][15]["results"] = serde_json::json!([{"amount": first}]);
                let mut pages = Vec::new();
                match aggregation {
                    "results" => {
                        costs["data"][15]["results"] = serde_json::json!([
                            {"amount": first}, {"amount": increment}, {"amount": cancellation}
                        ]);
                    }
                    "pages" => {
                        for amount in [increment, cancellation] {
                            let mut page = zero_cost_days(16, 16);
                            page["data"][0]["results"] = serde_json::json!([{"amount": amount}]);
                            pages.push(page.to_string());
                        }
                    }
                    _ => {
                        costs["data"][16]["results"] = serde_json::json!([{"amount": increment}]);
                        costs["data"][17]["results"] =
                            serde_json::json!([{"amount": cancellation}]);
                    }
                }
                pages.insert(0, costs.to_string());
                let report = serde_json::json!({
                    "accountId": "anthropic-local",
                    "generatedAt": "2026-07-19T12:00:00Z",
                    "capturedEndMicros": 1_784_462_400_000_000_i64,
                    "todayStart": "2026-07-19T00:00:00Z",
                    "weekStart": "2026-07-13T00:00:00Z",
                    "monthStart": "2026-07-01T00:00:00Z",
                    "usagePages": [],
                    "costPages": pages
                });
                assert!(matches!(
                    anthropic_provider_snapshot_from_report_json(&report.to_string()),
                    Err(AnthropicReportError::NumericOverflow)
                ));
            }
        }

        // An overflow on the in-progress day lies past the cutoff.
        let mut costs = zero_cost_days(1, 19);
        costs["data"][18]["results"] =
            serde_json::json!([{"amount": "9223372036854775807"}, {"amount": "1"}]);
        let report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T12:00:00Z",
            "capturedEndMicros": 1_784_462_400_000_000_i64,
            "todayStart": "2026-07-19T00:00:00Z",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [],
            "costPages": [costs.to_string()]
        });
        let account = anthropic_provider_snapshot_from_report_json(&report.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(account.week.spent, Some(Money::minor_units(0, "USD")));
    }

    #[test]
    fn requires_every_day_even_when_usage_has_no_row_for_a_missing_cost() {
        for (missing_day, missing_amount) in [(10, false), (16, false), (18, true)] {
            let mut costs = zero_cost_days(1, 18);
            let days = costs["data"].as_array_mut().unwrap();
            if missing_amount {
                days[17]["results"] = serde_json::json!([{"currency": "USD"}]);
            } else {
                days.remove(usize::from(missing_day - 1_u8));
            }
            let report = serde_json::json!({
                "accountId": "anthropic-local",
                "generatedAt": "2026-07-19T12:00:00Z",
                "capturedEndMicros": 1_784_462_400_000_000_i64,
                "todayStart": "2026-07-19T00:00:00Z",
                "weekStart": "2026-07-13T00:00:00Z",
                "monthStart": "2026-07-01T00:00:00Z",
                "usagePages": [],
                "costPages": [costs.to_string()]
            });
            let account = anthropic_provider_snapshot_from_report_json(&report.to_string())
                .unwrap()
                .provider_snapshot;
            assert_eq!(account.month.spent, None);
            assert_eq!(account.week.spent.is_some(), missing_day == 10);
            if missing_amount {
                assert_eq!(account.buckets.last().unwrap().cost, None);
            }
        }
    }

    #[test]
    fn exact_midnight_and_first_microsecond_share_completed_day_coverage() {
        for (stamp, micros, today, week, month) in [
            (
                "2026-07-20T00:00:00Z",
                1_784_505_600_000_000_i64,
                "2026-07-20",
                "2026-07-20",
                "2026-07-01",
            ),
            (
                "2026-07-20T00:00:00.000001Z",
                1_784_505_600_000_001,
                "2026-07-20",
                "2026-07-20",
                "2026-07-01",
            ),
            (
                "2026-08-01T00:00:00Z",
                1_785_542_400_000_000,
                "2026-08-01",
                "2026-07-27",
                "2026-08-01",
            ),
            (
                "2026-08-01T00:00:00.000001Z",
                1_785_542_400_000_001,
                "2026-08-01",
                "2026-07-27",
                "2026-08-01",
            ),
        ] {
            let mut costs = zero_cost_days(1, 31);
            costs["data"]
                .as_array_mut()
                .unwrap()
                .push(serde_json::json!({
                    "starting_at": "2026-08-01T00:00:00Z",
                    "ending_at": "2026-08-02T00:00:00Z",
                    "results": []
                }));
            let report = serde_json::json!({
                "accountId": "anthropic-local",
                "generatedAt": stamp,
                "capturedEndMicros": micros,
                "todayStart": format!("{today}T00:00:00Z"),
                "weekStart": format!("{week}T00:00:00Z"),
                "monthStart": format!("{month}T00:00:00Z"),
                "usagePages": [],
                "costPages": [costs.to_string()]
            });
            let account = anthropic_provider_snapshot_from_report_json(&report.to_string())
                .unwrap()
                .provider_snapshot;
            let midnight = format!("{today}T00:00:00Z");
            assert_eq!(
                account
                    .budget_coverage_end_exclusive
                    .as_ref()
                    .map(DateTimeUtc::as_str),
                Some(midnight.as_str())
            );
            // The period that starts at the cutoff has no completed day yet.
            let zero = Some(Money::minor_units(0, "USD"));
            let (expected_week, expected_month) = if week == today {
                (None, zero)
            } else {
                (zero, None)
            };
            assert_eq!(account.today.spent, None, "{stamp}");
            assert_eq!(account.week.spent, expected_week, "{stamp}");
            assert_eq!(account.month.spent, expected_month, "{stamp}");
            assert_eq!(
                account.last_successful_sync_at.as_ref().unwrap().as_str(),
                stamp
            );
        }
    }

    #[test]
    fn filters_cost_days_to_the_interval_and_normalizes_equivalent_utc_bounds() {
        let mut costs = zero_cost_days(1, 19);
        costs["data"][17]["starting_at"] = serde_json::json!("2026-07-18T03:00:00+03:00");
        costs["data"][17]["results"] = serde_json::json!([{"amount": "25", "currency": "USD"}]);
        // The in-progress day lies past the completed-days cutoff, whatever it reports.
        costs["data"][18]["results"] = serde_json::json!([{"amount": "7", "currency": "USD"}]);
        for day in ["2026-06-30", "2026-07-20"] {
            costs["data"]
                .as_array_mut()
                .unwrap()
                .push(serde_json::json!({
                    "starting_at": format!("{day}T00:00:00Z"),
                    "ending_at": "2026-07-21T00:00:00Z",
                    "results": [{"amount": "invalid", "currency": "EUR"}]
                }));
        }
        let mut report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T12:00:00Z",
            "capturedEndMicros": 1_784_462_400_000_000_i64,
            "todayStart": "2026-07-19T03:00:00+03:00",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [],
            "costPages": [costs.to_string()]
        });
        let account = anthropic_provider_snapshot_from_report_json(&report.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(account.buckets.len(), 18);
        assert_eq!(
            account.buckets[17].start_at.as_str(),
            "2026-07-18T00:00:00Z"
        );
        assert_eq!(account.week.spent, Some(Money::minor_units(25, "USD")));
        assert_eq!(account.today.spent, None);
        assert_eq!(
            utc_micros("2026-07-18T03:00:00+03:00").unwrap(),
            1_784_332_800_000_000
        );

        // A capture ending before the advertised cutoff cannot complete July 18.
        let mut early = report.clone();
        early["capturedEndMicros"] = serde_json::json!(1_784_332_800_000_000_i64);
        let early = anthropic_provider_snapshot_from_report_json(&early.to_string())
            .unwrap()
            .provider_snapshot;
        assert_eq!(
            early
                .budget_coverage_end_exclusive
                .as_ref()
                .map(DateTimeUtc::as_str),
            Some("2026-07-19T00:00:00Z")
        );
        assert_eq!(early.week.spent, None);
        assert_eq!(early.month.spent, None);

        report["generatedAt"] = serde_json::json!("2026-06-01T00:00:00Z");
        report["capturedEndMicros"] =
            serde_json::json!(utc_micros("2026-06-01T00:00:00Z").unwrap());
        for start in ["todayStart", "weekStart", "monthStart"] {
            report[start] = serde_json::json!("2026-06-01T00:00:00Z");
        }
        let empty = anthropic_provider_snapshot_from_report_json(&report.to_string())
            .unwrap()
            .provider_snapshot;
        assert!(empty.buckets.is_empty());
        assert_eq!(empty.today.spent, None);
        assert_eq!(empty.week.spent, None);
        assert_eq!(empty.month.spent, None);
    }

    #[test]
    fn rejects_a_non_usd_cost_currency() {
        let costs = serde_json::json!({
            "data": [{
                "starting_at": "2026-07-18T00:00:00Z",
                "ending_at": "2026-07-19T00:00:00Z",
                "results": [{"amount": "100", "currency": "eur"}]
            }]
        })
        .to_string();
        let report = serde_json::json!({
            "accountId": "anthropic-local",
            "generatedAt": "2026-07-19T12:00:00Z",
            "capturedEndMicros": 1_784_462_400_000_000_i64,
            "todayStart": "2026-07-19T00:00:00Z",
            "weekStart": "2026-07-13T00:00:00Z",
            "monthStart": "2026-07-01T00:00:00Z",
            "usagePages": [],
            "costPages": [costs]
        })
        .to_string();

        assert!(matches!(
            anthropic_provider_snapshot_from_report_json(&report),
            Err(AnthropicReportError::InvalidCurrency(currency)) if currency == "eur"
        ));

        // The same currency on the in-progress day lies past the cutoff.
        let mut in_progress: serde_json::Value = serde_json::from_str(&report).unwrap();
        in_progress["costPages"] = serde_json::json!([serde_json::json!({
            "data": [{
                "starting_at": "2026-07-19T00:00:00Z",
                "ending_at": "2026-07-20T00:00:00Z",
                "results": [{"amount": "100", "currency": "eur"}]
            }]
        })
        .to_string()]);
        let account = anthropic_provider_snapshot_from_report_json(&in_progress.to_string())
            .unwrap()
            .provider_snapshot;
        assert!(account.buckets.is_empty());
    }
}
