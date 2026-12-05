//! Cursor team daily history and billed calendar spend normalization.

#[cfg(test)]
use ward_pulse_core::model::{connection, ProviderKind};

use std::collections::BTreeMap;
use std::error::Error as StdError;
use std::fmt;

use serde::Deserialize;
use serde_json::{Map, Value};
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    BudgetPeriod, Money, ProviderConnectionId, ProviderErrorSummary, ProviderSnapshot,
    ProviderSource, ProviderStatus, UsageBucket,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: true,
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
    cost_buckets: BucketCapabilities::DAILY,
    supports_usage_model_breakdown: false,
    supports_dated_model_history: false,
    supports_cost_model_breakdown: false,
    supports_workspace_breakdown: false,
    supports_active_agents: false,
    budget_periods: crate::ALL_BUDGET_PERIODS,
    budget_spend_coverage: BudgetSpendCoverage::CurrentDay,
};

#[derive(Clone, Debug, PartialEq)]
pub struct CursorPlatformReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum CursorPlatformReportError {
    Json(serde_json::Error),
    InvalidDate,
    InvalidReport,
    NumericOverflow,
}

impl fmt::Display for CursorPlatformReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid Cursor Admin report JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidDate => formatter.write_str("invalid Cursor usage date"),
            Self::InvalidReport => formatter.write_str("invalid Cursor billing report"),
            Self::NumericOverflow => formatter.write_str("Cursor report value overflow"),
        }
    }
}

impl StdError for CursorPlatformReportError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        match self {
            Self::Json(error) => Some(error),
            Self::InvalidDate | Self::InvalidReport | Self::NumericOverflow => None,
        }
    }
}

/// Normalizes sanitized team reports; spend comes only from billed ledger amounts.
pub fn cursor_platform_snapshot_from_report_json(
    report_json: &str,
) -> Result<CursorPlatformReportSnapshot, CursorPlatformReportError> {
    let report: RawReport =
        serde_json::from_str(report_json).map_err(CursorPlatformReportError::Json)?;

    let mut requests_by_day = BTreeMap::<String, Option<u64>>::new();
    for page_json in &report.daily_usage_pages {
        let page: RawDailyUsagePage =
            serde_json::from_str(page_json).map_err(CursorPlatformReportError::Json)?;
        for row in page.data {
            let day = row.day.ok_or(CursorPlatformReportError::InvalidDate)?;
            // Funding channels count raw events; feature counters overlap those events.
            let requests = match (
                row.subscription_included_reqs,
                row.usage_based_reqs,
                row.api_key_reqs,
            ) {
                (Some(included), Some(usage_based), Some(api_key)) => {
                    Some(included.saturating_add(usage_based).saturating_add(api_key))
                }
                _ => None,
            };
            let entry = requests_by_day.entry(day).or_insert(Some(0));
            *entry = entry
                .zip(requests)
                .map(|(total, requests)| total.saturating_add(requests));
        }
    }

    let spend = calendar_spend(&report)?;
    let (status, last_error) = match report.billing_stop {
        Some(stop) => {
            let (status, code, message) = match stop {
                BillingStop::WorkLimit => (
                    ProviderStatus::Warning,
                    "reportingWorkLimit",
                    "Billing retrieval limit reached. Check the team billing ledger for spend.",
                ),
                BillingStop::RateLimited => (
                    ProviderStatus::RateLimited,
                    "reportingRateLimited",
                    "Billing requests were throttled. Wait before refreshing.",
                ),
            };
            (
                status,
                Some(ProviderErrorSummary {
                    code: code.into(),
                    message: message.into(),
                }),
            )
        }
        None => (ProviderStatus::Ok, None),
    };

    let buckets = requests_by_day
        .into_iter()
        .map(|(day, requests)| {
            let end = next_date(&day)?;
            Ok(UsageBucket {
                start_at: DateTimeUtc::new(format!("{day}T00:00:00Z")),
                end_at: DateTimeUtc::new(format!("{end}T00:00:00Z")),
                cost: None,
                input_tokens: None,
                output_tokens: None,
                cached_tokens: None,
                total_tokens: None,
                token_total_unavailable: false,
                requests,
                model: None,
                project: None,
                user: None,
            })
        })
        .collect::<Result<Vec<_>, _>>()?;

    Ok(CursorPlatformReportSnapshot {
        generated_at: report.generated_at.clone(),
        provider_snapshot: ProviderSnapshot {
            account_id: report.account_id,
            source: ProviderSource::connection(ProviderConnectionId::CursorPlatform),
            history_owner: None,
            status,
            today: calculate_budget_state(BudgetPeriod::Today, spend[0].clone(), None, None),
            week: calculate_budget_state(BudgetPeriod::Week, spend[1].clone(), None, None),
            month: calculate_budget_state(BudgetPeriod::Month, spend[2].clone(), None, None),
            api_funds_available: None,
            credits: Vec::new(),
            allowances: Vec::new(),
            buckets,
            model_breakdown: Vec::new(),
            last_successful_sync_at: Some(report.generated_at),
            last_error,
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
        },
    })
}

/// Cursor returns at most this many billing items per page.
const BILLING_PAGE_SIZE: usize = 500;

/// Pages a report may carry before retrieval is treated as runaway.
const MAX_BILLING_PAGES: usize = 100;

/// Sums billed `usage` items; credits, adjustments and usage types never contribute.
fn calendar_spend(report: &RawReport) -> Result<[Option<Money>; 3], CursorPlatformReportError> {
    use CursorPlatformReportError::{InvalidReport, Json};
    let stopped = report.billing_stop.is_some();
    let starts = [
        report.today_start_ms,
        report.week_start_ms,
        report.month_start_ms,
    ];
    if report.request_start_ms != report.week_start_ms.min(report.month_start_ms)
        || report.today_start_ms < report.week_start_ms
        || report.today_start_ms < report.month_start_ms
        || report.request_start_ms > report.end_exclusive_ms
    {
        return Err(InvalidReport);
    }
    if report.request_start_ms == report.end_exclusive_ms {
        return if report.billing_item_pages.is_empty() && !stopped {
            Ok([None, None, None])
        } else {
            Err(InvalidReport)
        };
    }
    if report.billing_item_pages.len() > MAX_BILLING_PAGES {
        return Err(InvalidReport);
    }
    let mut cursors = Vec::<String>::new();
    let mut terminal = false;
    let mut complete = true;
    let mut totals = [Decimal::ZERO; 3];
    for raw in &report.billing_item_pages {
        if terminal {
            return Err(InvalidReport);
        }
        let page: Value = serde_json::from_str(raw).map_err(Json)?;
        let (Some(Value::Array(items)), Some(Value::Object(pagination))) =
            (page.get("data"), page.get("pagination"))
        else {
            return Err(InvalidReport);
        };
        if items.len() > BILLING_PAGE_SIZE {
            return Err(InvalidReport);
        }
        match (pagination.get("hasMore"), pagination.get("nextCursor")) {
            (Some(Value::Bool(true)), Some(Value::String(cursor)))
                if !cursor.is_empty() && !cursors.contains(cursor) =>
            {
                cursors.push(cursor.clone());
            }
            (Some(Value::Bool(false)), None) => terminal = true,
            _ => return Err(InvalidReport),
        }
        for item in items {
            let Value::Object(item) = item else {
                return Err(InvalidReport);
            };
            let timestamp = match item.get("eventTime") {
                None | Some(Value::Null) => {
                    complete = false;
                    continue;
                }
                Some(Value::String(stamp)) => event_time_ms(stamp).ok_or(InvalidReport)?,
                Some(_) => return Err(InvalidReport),
            };
            if timestamp < report.request_start_ms || timestamp >= report.end_exclusive_ms {
                return Err(InvalidReport);
            }
            match item.get("chargeCategory").and_then(Value::as_str) {
                Some("usage") => {}
                Some("credit" | "adjustment") => continue,
                _ => {
                    complete = false;
                    continue;
                }
            }
            let Some(amount) = contracted_cents(item)? else {
                complete = false;
                continue;
            };
            if stopped {
                continue;
            }
            for (start, sum) in starts.iter().zip(&mut totals) {
                if timestamp >= *start {
                    sum.add(amount)?;
                }
            }
        }
    }
    match (stopped, terminal) {
        (true, false) => return Ok([None, None, None]),
        (false, true) => {}
        _ => return Err(InvalidReport),
    }
    let mut spent = [None, None, None];
    for ((start, total), money) in starts.iter().zip(totals).zip(&mut spent) {
        if complete && *start < report.end_exclusive_ms {
            *money = Some(Money::minor_units(total.round()?, "USD"));
        }
    }
    Ok(spent)
}

/// Exact USD cents of a usage item, or `None` when its pricing is missing or malformed.
fn contracted_cents(
    item: &Map<String, Value>,
) -> Result<Option<Decimal>, CursorPlatformReportError> {
    let Some(Value::Object(pricing)) = item.get("pricing") else {
        return Ok(None);
    };
    if pricing.get("currency").and_then(Value::as_str) != Some("USD") {
        return Ok(None);
    }
    match pricing.get("contracted") {
        Some(Value::String(dollars)) => Decimal::parse_dollars(dollars),
        _ => Ok(None),
    }
}

/// Decimal cents remain exact through summation; the public model receives rounded cents.
#[derive(Clone, Copy, Debug)]
struct Decimal {
    coefficient: i128,
    scale: u32,
}

impl Decimal {
    const ZERO: Self = Self {
        coefficient: 0,
        scale: 0,
    };

    /// Converts a `-?[0-9]+(\.[0-9]+)?` dollar string to cents; other text is malformed.
    fn parse_dollars(raw: &str) -> Result<Option<Self>, CursorPlatformReportError> {
        use CursorPlatformReportError::NumericOverflow;
        let (negative, unsigned) = match raw.strip_prefix('-') {
            Some(unsigned) => (true, unsigned),
            None => (false, raw),
        };
        let (whole, fraction) = unsigned.split_once('.').unwrap_or((unsigned, "0"));
        let digits =
            |part: &str| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit());
        if !digits(whole) || !digits(fraction) {
            return Ok(None);
        }
        let fraction = fraction.trim_end_matches('0');
        let sign = if negative { "-" } else { "" };
        let mut coefficient = format!("{sign}{whole}{fraction}")
            .parse::<i128>()
            .map_err(|_| NumericOverflow)?;
        let scale = match u32::try_from(fraction.len()).map_err(|_| NumericOverflow)? {
            scale @ 2.. => scale - 2,
            scale => {
                coefficient = coefficient
                    .checked_mul(power_of_ten(2 - scale)?)
                    .ok_or(NumericOverflow)?;
                0
            }
        };
        power_of_ten(scale)?;
        Ok(Some(Self { coefficient, scale }))
    }

    fn add(&mut self, other: Self) -> Result<(), CursorPlatformReportError> {
        use CursorPlatformReportError::NumericOverflow;
        let scale = self.scale.max(other.scale);
        let left = self
            .coefficient
            .checked_mul(power_of_ten(scale - self.scale)?);
        let right = other
            .coefficient
            .checked_mul(power_of_ten(scale - other.scale)?);
        self.coefficient = left
            .zip(right)
            .and_then(|(a, b)| a.checked_add(b))
            .ok_or(NumericOverflow)?;
        self.scale = scale;
        while self.scale > 0 && self.coefficient % 10 == 0 {
            self.coefficient /= 10;
            self.scale -= 1;
        }
        Ok(())
    }

    fn round(self) -> Result<i64, CursorPlatformReportError> {
        use CursorPlatformReportError::NumericOverflow;
        let divisor = power_of_ten(self.scale)?;
        let mut cents = self.coefficient / divisor;
        if self.scale > 0 && (self.coefficient % divisor).abs() >= divisor / 2 {
            cents = cents
                .checked_add(self.coefficient.signum())
                .ok_or(NumericOverflow)?;
        }
        i64::try_from(cents).map_err(|_| NumericOverflow)
    }
}

fn power_of_ten(scale: u32) -> Result<i128, CursorPlatformReportError> {
    10_i128
        .checked_pow(scale)
        .ok_or(CursorPlatformReportError::NumericOverflow)
}

/// Epoch milliseconds of a Gregorian `YYYY-MM-DDTHH:MM:SS.mmmZ` instant.
fn event_time_ms(value: &str) -> Option<i64> {
    let bytes = value.as_bytes();
    if bytes.len() != 24
        || !value.is_ascii()
        || [4, 7, 10, 13, 16, 19, 23]
            .iter()
            .zip(b"--T::.Z")
            .any(|(&index, &separator)| bytes[index] != separator)
    {
        return None;
    }
    let number = |range: std::ops::Range<usize>| {
        let part = &value[range];
        if part.bytes().all(|byte| byte.is_ascii_digit()) {
            part.parse::<u32>().ok()
        } else {
            None
        }
    };
    let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
    let (hour, minute, second) = (number(11..13)?, number(14..16)?, number(17..19)?);
    let millis = number(20..23)?;
    if !(1..=12).contains(&month)
        || day == 0
        || day > days_in_month(year, month)
        || hour > 23
        || minute > 59
        || second > 59
    {
        return None;
    }
    // Days since 1970-01-01 in the proleptic Gregorian calendar, with March-based years.
    let year = i64::from(year) - i64::from(month <= 2);
    let era = year.div_euclid(400);
    let year_of_era = year - era * 400;
    let day_of_year = (153 * ((i64::from(month) + 9) % 12) + 2) / 5 + i64::from(day) - 1;
    let days = era * 146_097 + year_of_era * 365 + year_of_era / 4 - year_of_era / 100
        + day_of_year
        - 719_468;
    let seconds =
        days * 86_400 + i64::from(hour) * 3_600 + i64::from(minute) * 60 + i64::from(second);
    Some(seconds * 1_000 + i64::from(millis))
}

fn days_in_month(year: u32, month: u32) -> u32 {
    match month {
        2 if year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        _ => 31,
    }
}

fn next_date(value: &str) -> Result<String, CursorPlatformReportError> {
    let mut parts = value.split('-');
    let mut year = parts
        .next()
        .and_then(|part| part.parse::<u32>().ok())
        .ok_or(CursorPlatformReportError::InvalidDate)?;
    let mut month = parts
        .next()
        .and_then(|part| part.parse::<u32>().ok())
        .ok_or(CursorPlatformReportError::InvalidDate)?;
    let mut day = parts
        .next()
        .and_then(|part| part.parse::<u32>().ok())
        .ok_or(CursorPlatformReportError::InvalidDate)?;
    if parts.next().is_some() || !(1..=12).contains(&month) {
        return Err(CursorPlatformReportError::InvalidDate);
    }

    let days_in_month = days_in_month(year, month);
    if day == 0 || day > days_in_month {
        return Err(CursorPlatformReportError::InvalidDate);
    }

    if day < days_in_month {
        day += 1;
    } else if month < 12 {
        month += 1;
        day = 1;
    } else {
        year = year
            .checked_add(1)
            .ok_or(CursorPlatformReportError::InvalidDate)?;
        month = 1;
        day = 1;
    }

    Ok(format!("{year:04}-{month:02}-{day:02}"))
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawReport {
    account_id: String,
    generated_at: DateTimeUtc,
    daily_usage_pages: Vec<String>,
    billing_item_pages: Vec<String>,
    billing_stop: Option<BillingStop>,
    request_start_ms: i64,
    end_exclusive_ms: i64,
    today_start_ms: i64,
    week_start_ms: i64,
    month_start_ms: i64,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
enum BillingStop {
    WorkLimit,
    RateLimited,
}

#[derive(Debug, Deserialize)]
struct RawDailyUsagePage {
    data: Vec<RawDailyUsageRow>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawDailyUsageRow {
    #[serde(default)]
    day: Option<String>,
    #[serde(default)]
    subscription_included_reqs: Option<u64>,
    #[serde(default)]
    usage_based_reqs: Option<u64>,
    #[serde(default)]
    api_key_reqs: Option<u64>,
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const MONTH: i64 = 1_782_864_000_000; // 2026-07-01 00:00 UTC.
    const WEEK: i64 = 1_783_900_800_000; // 2026-07-13 00:00 UTC.
    const TODAY: i64 = 1_784_419_200_000; // 2026-07-19 00:00 UTC.
    const END: i64 = 1_784_462_400_000; // 2026-07-19 12:00 UTC.
    const NOON: &str = "2026-07-19T11:00:00.000Z";

    fn usage(event_time: &str, contracted: &str) -> Value {
        json!({"eventTime": event_time, "chargeCategory": "usage",
            "pricing": {"currency": "USD", "contracted": contracted}})
    }

    fn page(items: Vec<Value>, next_cursor: Option<&str>) -> Value {
        let pagination = match next_cursor {
            Some(cursor) => json!({"hasMore": true, "nextCursor": cursor}),
            None => json!({"hasMore": false}),
        };
        json!({"data": items, "pagination": pagination})
    }

    fn envelope(pages: Vec<Value>) -> Value {
        json!({"accountId": "cursor-team-local", "generatedAt": "2026-07-19T12:00:00Z",
            "requestStartMs": MONTH, "endExclusiveMs": END, "todayStartMs": TODAY,
            "weekStartMs": WEEK, "monthStartMs": MONTH,
            "dailyUsagePages": [include_str!("../../../../fixtures/providers/cursor/daily_usage.json")],
            "billingItemPages": pages.into_iter().map(|page| page.to_string()).collect::<Vec<_>>()})
    }

    fn normalize(report: &Value) -> Result<ProviderSnapshot, CursorPlatformReportError> {
        cursor_platform_snapshot_from_report_json(&report.to_string())
            .map(|value| value.provider_snapshot)
    }

    fn amounts(snapshot: &ProviderSnapshot) -> [Option<i64>; 3] {
        [&snapshot.today, &snapshot.week, &snapshot.month].map(|budget| {
            budget.spent.as_ref().map(|money| {
                assert_eq!(money.currency.as_str(), "USD");
                money.minor_units
            })
        })
    }

    fn billed(items: Vec<Value>) -> [Option<i64>; 3] {
        amounts(&normalize(&envelope(vec![page(items, None)])).unwrap())
    }

    fn invalid(report: &Value) -> bool {
        matches!(
            normalize(report),
            Err(CursorPlatformReportError::InvalidReport)
        )
    }

    #[test]
    fn normalizes_billed_calendar_spend_and_preserves_daily_funding() {
        let page: Value = serde_json::from_str(include_str!(
            "../../../../fixtures/providers/cursor/billing_items.json"
        ))
        .unwrap();
        let snapshot = normalize(&envelope(vec![page])).unwrap();
        assert_eq!(amounts(&snapshot), [Some(20), Some(50), Some(4326)]);
        assert_eq!(
            snapshot.source.provider().legacy_provider(),
            ProviderKind::Cursor
        );
        assert_eq!(
            snapshot.source.explicit_connection(),
            Some(connection::CURSOR_PLATFORM)
        );
        assert_eq!(
            snapshot
                .buckets
                .iter()
                .map(|bucket| bucket.requests)
                .collect::<Vec<_>>(),
            vec![Some(45), Some(64)]
        );
        assert!(snapshot
            .buckets
            .iter()
            .all(|bucket| bucket.model.is_none() && bucket.cost.is_none()));
        assert!(snapshot.model_breakdown.is_empty());
    }

    #[test]
    fn excludes_credits_and_adjustments_after_checking_their_times() {
        let mut credit = usage(NOON, "-9.99");
        credit["chargeCategory"] = json!("credit");
        let mut adjustment = json!({"eventTime": NOON, "chargeCategory": "adjustment"});
        assert_eq!(
            billed(vec![
                usage(NOON, "0.50"),
                credit.clone(),
                adjustment.clone()
            ]),
            [Some(50); 3]
        );
        for balance in [&mut credit, &mut adjustment] {
            balance["eventTime"] = json!("2026-07-19T12:00:00.000Z");
            assert!(invalid(&envelope(vec![page(vec![balance.clone()], None)])));
        }
    }

    #[test]
    fn counts_positive_contracted_usage_without_a_usage_type() {
        assert_eq!(billed(vec![usage(NOON, "0.25")]), [Some(25); 3]);
    }

    #[test]
    fn counts_positive_contracted_usage_labelled_included() {
        let mut row = usage(NOON, "0.25");
        row["usageType"] = json!("included");
        assert_eq!(billed(vec![row]), [Some(25); 3]);
    }

    #[test]
    fn converts_dollar_strings_to_exact_cents() {
        for (contracted, cents) in [
            ("42", 4200),
            ("1.2", 120),
            ("1.2000000000", 120),
            ("0.0050000000", 1),
            ("-0.0050000000", -1),
            ("-1.5", -150),
            ("0.0000000000", 0),
            ("-0", 0),
        ] {
            assert_eq!(
                billed(vec![usage(NOON, contracted)]),
                [Some(cents); 3],
                "{contracted}"
            );
        }
    }

    #[test]
    fn sums_signed_sub_cent_amounts_before_rounding_once() {
        for (left, right, expected) in [
            ("0.0025", "0.0025", 1),
            ("-0.0025", "-0.0025", -1),
            ("0.0024", "0.0025", 0),
            ("-0.0024", "-0.0025", 0),
            ("1.00", "-0.4951", 50),
            ("-1.00", "0.4951", -50),
            (
                "1701411834604692317316873037158841057.27",
                "-1701411834604692317316873037158841057.27",
                0,
            ),
        ] {
            assert_eq!(
                billed(vec![usage(NOON, left), usage(NOON, right)]),
                [Some(expected); 3],
                "{left} + {right}"
            );
        }
    }

    #[test]
    fn reports_checked_arithmetic_overflow() {
        for items in [
            vec![usage(NOON, "1701411834604692317316873037158841057.27")],
            vec![usage(NOON, "17014118346046923173168730371588410572")],
            vec![usage(NOON, "92233720368547758.08")],
            vec![usage(NOON, &format!("0.{}1", "0".repeat(40)))],
            vec![
                usage(NOON, "1701411834604692317316873037158841057.27"),
                usage(NOON, "0.01"),
            ],
        ] {
            assert!(matches!(
                normalize(&envelope(vec![page(items, None)])),
                Err(CursorPlatformReportError::NumericOverflow)
            ));
        }
    }

    #[test]
    fn leaves_every_period_unknown_for_incomplete_usage_items() {
        let mut variants = Vec::new();
        for contracted in [
            json!("1e0"),
            json!("+1"),
            json!(" 1"),
            json!("1 "),
            json!(".1"),
            json!("1."),
            json!(""),
            json!("-"),
            json!("1.2.3"),
            json!(1),
            Value::Null,
        ] {
            let mut row = usage(NOON, "0");
            row["pricing"]["contracted"] = contracted;
            variants.push(row);
        }
        for (pointer, value) in [
            ("/chargeCategory", json!("refund")),
            ("/chargeCategory", Value::Null),
            ("/pricing", Value::Null),
            ("/pricing", json!("0.10")),
            ("/pricing/currency", json!("EUR")),
            ("/pricing/currency", Value::Null),
            ("/eventTime", Value::Null),
        ] {
            let mut row = usage(NOON, "0.10");
            *row.pointer_mut(pointer).unwrap() = value;
            variants.push(row);
        }
        for key in ["eventTime", "chargeCategory", "pricing"] {
            let mut row = usage(NOON, "0.10");
            row.as_object_mut().unwrap().remove(key);
            variants.push(row);
        }
        for key in ["currency", "contracted"] {
            let mut row = usage(NOON, "0.10");
            row["pricing"].as_object_mut().unwrap().remove(key);
            variants.push(row);
        }
        for row in variants {
            assert_eq!(
                billed(vec![usage(NOON, "0.20"), row.clone()]),
                [None; 3],
                "{row}"
            );
            let late = usage("2026-07-19T12:00:00.000Z", "0.01");
            assert!(invalid(&envelope(vec![page(vec![row, late], None)])));
        }
    }

    #[test]
    fn compares_event_times_at_each_inclusive_start_and_exclusive_cutoff() {
        let rows = [
            ("2026-07-01T00:00:00.000Z", "0.01"),
            ("2026-07-12T23:59:59.999Z", "0.02"),
            ("2026-07-13T00:00:00.000Z", "0.04"),
            ("2026-07-18T23:59:59.999Z", "0.08"),
            ("2026-07-19T00:00:00.000Z", "0.16"),
            ("2026-07-19T11:59:59.999Z", "0.32"),
        ];
        assert_eq!(
            billed(rows.map(|(time, amount)| usage(time, amount)).to_vec()),
            [Some(48), Some(60), Some(63)]
        );
        for outside in ["2026-06-30T23:59:59.999Z", "2026-07-19T12:00:00.000Z"] {
            let report = envelope(vec![page(vec![usage(outside, "0.01")], None)]);
            assert!(invalid(&report), "{outside}");
        }
    }

    #[test]
    fn parses_only_gregorian_millisecond_utc_event_times() {
        for (stamp, millis) in [
            ("1970-01-01T00:00:00.000Z", 0),
            ("2026-07-19T00:00:00.000Z", TODAY),
            ("2026-07-19T11:59:59.999Z", END - 1),
            ("2028-02-29T00:00:00.000Z", 1_835_395_200_000),
            ("2000-02-29T23:59:59.999Z", 951_868_799_999),
            ("2026-12-31T23:59:59.999Z", 1_798_761_599_999),
        ] {
            assert_eq!(event_time_ms(stamp), Some(millis), "{stamp}");
        }
        for stamp in [
            "2026-02-29T00:00:00.000Z",
            "1900-02-29T00:00:00.000Z",
            "2026-04-31T00:00:00.000Z",
            "2026-13-01T00:00:00.000Z",
            "2026-07-00T00:00:00.000Z",
            "2026-07-19T24:00:00.000Z",
            "2026-07-19T11:60:00.000Z",
            "2026-07-19T11:00:60.000Z",
            "2026-07-19T11:00:00Z",
            "2026-07-19T11:00:00.0000Z",
            "2026-07-19T11:00:00.000+00:00",
            "2026-07-19 11:00:00.000Z",
            "2026-07-19T11:00:00.000z",
            "2026-07-19T11:00:+0.000Z",
            "2026-07-19T11:00:00.0\u{e9}Z",
        ] {
            assert_eq!(event_time_ms(stamp), None, "{stamp}");
        }
        for stamp in [json!("2026-07-19T11:00:00Z"), json!(TODAY), json!({})] {
            let mut row = usage(NOON, "0.01");
            row["eventTime"] = stamp;
            assert!(invalid(&envelope(vec![page(vec![row], None)])));
        }
    }

    #[test]
    fn follows_distinct_cursors_to_the_terminal_page() {
        let row = usage(NOON, "0.0025");
        let pages = vec![
            page(vec![row.clone()], Some("c1")),
            page(vec![], Some("c2")),
            page(vec![row], None),
        ];
        assert_eq!(amounts(&normalize(&envelope(pages)).unwrap()), [Some(1); 3]);
        let full = (0..99)
            .map(|index| page(vec![], Some(format!("c{index}").as_str())))
            .chain([page(vec![usage(NOON, "0.01"); 500], None)])
            .collect::<Vec<_>>();
        assert_eq!(full.len(), 100);
        assert_eq!(
            amounts(&normalize(&envelope(full)).unwrap()),
            [Some(500); 3]
        );
    }

    #[test]
    fn explicitly_stopped_billing_preserves_history_and_never_uses_prefix_spend() {
        // Both amounts fit individually; aligning their scales overflows a sum.
        let items = vec![
            usage(NOON, "99.00"),
            usage(NOON, &format!("0.{}1", "0".repeat(36))),
        ];
        assert!(matches!(
            normalize(&envelope(vec![page(items.clone(), None)])),
            Err(CursorPlatformReportError::NumericOverflow)
        ));
        for (stop, pages, status, code) in [
            (
                "rateLimited",
                vec![],
                ProviderStatus::RateLimited,
                "reportingRateLimited",
            ),
            (
                "workLimit",
                vec![page(items, Some("c"))],
                ProviderStatus::Warning,
                "reportingWorkLimit",
            ),
        ] {
            let mut report = envelope(pages);
            report["billingStop"] = json!(stop);
            let snapshot = normalize(&report).unwrap();
            assert_eq!(amounts(&snapshot), [None; 3]);
            assert_eq!(snapshot.status, status);
            assert_eq!(snapshot.last_error.unwrap().code, code);
            assert_eq!(snapshot.buckets.last().unwrap().requests, Some(64));
        }
    }

    #[test]
    fn a_stop_still_requires_a_valid_continuing_prefix() {
        for pages in [
            vec![page(vec![], None)],
            vec![page(
                vec![usage("2026-07-19T12:00:00.000Z", "1")],
                Some("c"),
            )],
            vec![page(vec![], Some("c")), page(vec![], Some("c"))],
        ] {
            let mut report = envelope(pages);
            report["billingStop"] = json!("workLimit");
            assert!(invalid(&report));
        }
    }

    #[test]
    fn rejects_malformed_pages_cursors_and_sequences() {
        let row = usage(NOON, "0.01");
        let terminal = page(vec![row.clone()], None);
        let mut sequences = vec![
            vec![],
            vec![page(vec![row.clone()], Some("c"))],
            vec![terminal.clone(), terminal.clone()],
            vec![
                page(vec![], Some("c")),
                page(vec![], Some("c")),
                terminal.clone(),
            ],
            vec![page(vec![row.clone(); 501], None)],
            vec![json!([])],
            (0..100)
                .map(|index| page(vec![], Some(format!("c{index}").as_str())))
                .chain([terminal.clone()])
                .collect(),
        ];
        for (pointer, value) in [
            ("/data", Value::Null),
            ("/data", json!({})),
            ("/data", json!([1])),
            ("/data", json!([[]])),
            ("/pagination", Value::Null),
            ("/pagination", json!([])),
            ("/pagination/hasMore", Value::Null),
            ("/pagination/hasMore", json!("false")),
            ("/pagination/hasMore", json!(0)),
        ] {
            let mut changed = terminal.clone();
            *changed.pointer_mut(pointer).unwrap() = value;
            sequences.push(vec![changed]);
        }
        for key in ["data", "pagination"] {
            let mut changed = terminal.clone();
            changed.as_object_mut().unwrap().remove(key);
            sequences.push(vec![changed]);
        }
        let mut missing = terminal.clone();
        missing["pagination"]
            .as_object_mut()
            .unwrap()
            .remove("hasMore");
        sequences.push(vec![missing]);
        for cursor in [Value::Null, json!(""), json!(1)] {
            let mut continued = page(vec![], Some("c"));
            continued["pagination"]["nextCursor"] = cursor;
            sequences.push(vec![continued, terminal.clone()]);
        }
        let mut uncursored = page(vec![], Some("c"));
        uncursored["pagination"]
            .as_object_mut()
            .unwrap()
            .remove("nextCursor");
        sequences.push(vec![uncursored, terminal.clone()]);
        for cursor in [json!("c"), Value::Null] {
            let mut ended = terminal.clone();
            ended["pagination"]["nextCursor"] = cursor;
            sequences.push(vec![ended]);
        }
        for pages in sequences {
            let report = envelope(pages);
            assert!(invalid(&report), "{report}");
        }
    }

    #[test]
    fn requires_a_billing_page_list_and_valid_calendar_bounds() {
        let terminal = page(vec![], None);
        let mut legacy = envelope(vec![terminal.clone()]);
        legacy.as_object_mut().unwrap().remove("billingItemPages");
        legacy["usageEventPages"] = json!([]);
        assert!(matches!(
            normalize(&legacy),
            Err(CursorPlatformReportError::Json(_))
        ));
        let mut malformed = envelope(vec![]);
        malformed["billingItemPages"] = json!(["{"]);
        assert!(matches!(
            normalize(&malformed),
            Err(CursorPlatformReportError::Json(_))
        ));
        for (key, value) in [
            ("endExclusiveMs", MONTH - 1),
            ("requestStartMs", WEEK),
            ("requestStartMs", MONTH - 1),
            ("todayStartMs", WEEK - 1),
            ("weekStartMs", TODAY + 1),
        ] {
            let mut report = envelope(vec![terminal.clone()]);
            report[key] = json!(value);
            assert!(invalid(&report), "{key}");
        }
    }

    #[test]
    fn terminal_empty_is_zero_only_for_elapsed_periods() {
        assert_eq!(billed(vec![]), [Some(0); 3]);

        let mut skipped = envelope(vec![]);
        skipped["generatedAt"] = json!("2026-06-01T00:00:00.000500Z");
        for key in [
            "endExclusiveMs",
            "requestStartMs",
            "todayStartMs",
            "weekStartMs",
            "monthStartMs",
        ] {
            skipped[key] = json!(1_780_272_000_000_i64);
        }
        assert_eq!(amounts(&normalize(&skipped).unwrap()), [None; 3]);
        skipped["billingStop"] = json!("workLimit");
        assert!(invalid(&skipped));
        skipped.as_object_mut().unwrap().remove("billingStop");
        skipped["billingItemPages"] = json!([page(vec![], None).to_string()]);
        assert!(invalid(&skipped));

        let cutoff = 1_785_542_400_000_i64; // 2026-08-01 00:00 UTC.
        let week = 1_785_110_400_000_i64; // 2026-07-27 00:00 UTC.
        let mut wider = envelope(vec![page(vec![], None)]);
        wider["generatedAt"] = json!("2026-08-01T00:00:00.000500Z");
        wider["endExclusiveMs"] = json!(cutoff);
        wider["todayStartMs"] = json!(cutoff);
        wider["monthStartMs"] = json!(cutoff);
        wider["weekStartMs"] = json!(week);
        wider["requestStartMs"] = json!(week);
        assert_eq!(amounts(&normalize(&wider).unwrap()), [None, Some(0), None]);
        wider["todayStartMs"] = json!(cutoff + 1);
        assert_eq!(amounts(&normalize(&wider).unwrap()), [None, Some(0), None]);

        let monday = 1_784_505_600_000_i64; // 2026-07-20 00:00 UTC.
        let mut monday_report = envelope(vec![page(vec![], None)]);
        monday_report["generatedAt"] = json!("2026-07-20T00:00:00.000500Z");
        monday_report["endExclusiveMs"] = json!(monday);
        monday_report["todayStartMs"] = json!(monday);
        monday_report["weekStartMs"] = json!(monday);
        assert_eq!(
            amounts(&normalize(&monday_report).unwrap()),
            [None, None, Some(0)]
        );
    }

    #[test]
    fn preserves_unknown_funding_counts_and_saturating_canonical_zeros() {
        let mut report = envelope(vec![page(vec![], None)]);
        report["dailyUsagePages"] = json!([json!({"data": [
            {"day": "2026-07-18", "subscriptionIncludedReqs": 0, "usageBasedReqs": 0, "apiKeyReqs": 0, "composerRequests": 900},
            {"day": "2026-07-19", "subscriptionIncludedReqs": u64::MAX, "usageBasedReqs": 1, "apiKeyReqs": 1}
        ]}).to_string()]);
        let snapshot = normalize(&report).unwrap();
        assert_eq!(
            snapshot
                .buckets
                .iter()
                .map(|bucket| bucket.requests)
                .collect::<Vec<_>>(),
            vec![Some(0), Some(u64::MAX)]
        );
        for field in ["subscriptionIncludedReqs", "usageBasedReqs", "apiKeyReqs"] {
            for null in [false, true] {
                let complete = json!({"day": "2026-07-19", "subscriptionIncludedReqs": 1, "usageBasedReqs": 2, "apiKeyReqs": 3});
                let mut missing = complete.clone();
                if null {
                    missing[field] = Value::Null;
                } else {
                    missing.as_object_mut().unwrap().remove(field);
                }
                report["dailyUsagePages"] = json!([
                    json!({"data": [complete]}).to_string(),
                    json!({"data": [missing]}).to_string()
                ]);
                assert_eq!(
                    normalize(&report).unwrap().buckets[0].requests,
                    None,
                    "{field}"
                );
            }
        }
    }
}
