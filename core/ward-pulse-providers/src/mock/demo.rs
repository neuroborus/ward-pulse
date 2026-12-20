//! Multi-provider dashboards built from sanitized provider fixtures.
//!
//! The Debug variant backs the phone Settings "Mock data" toggle so debug builds can
//! exercise Codex / Claude / Cursor / OpenAI UI without live credentials. The product
//! variant backs the public Demo mode with the sources available in the Play build.
//! Debug refreshes use different seeds to exercise healthy, warning, and rate-limited cases.
//! The phone uses a fixed seed for the product sample.

use std::error::Error as StdError;
use std::fmt;

use serde_json::{json, Value};
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::build_dashboard_snapshot;
use ward_pulse_core::model::{
    AllowanceSource, AllowanceState, BudgetState, DashboardSnapshot, Money, ProviderConnectionId,
    ProviderSnapshot, ProviderStatus, Quantity, QuantityUnit, SourceOrigin,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::allowance::{percent_status, worst_status};
use crate::anthropic::{
    anthropic_provider_snapshot_from_report_json, claude_provider_snapshot_from_report_json,
};
use crate::cursor::{
    cursor_plan_snapshot_from_report_json, cursor_platform_snapshot_from_report_json,
};
use crate::openai::openai_provider_snapshot_from_report_json;
use crate::openai::plan::codex_provider_snapshot_from_report_json;
use crate::{connection_capabilities, BudgetSpendCoverage};

const CODEX_FIXTURE: &str = include_str!("../../../../fixtures/providers/codex/report.json");
const CLAUDE_OAUTH_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/claude/oauth_usage.json");
const CLAUDE_FABLE_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/claude/oauth_usage_max_fable_synthetic.json");
const CLAUDE_USAGE_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/claude/usage_report.json");
const CLAUDE_COST_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/claude/cost_report.json");
const CURSOR_PLAN_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/cursor/usage_summary.json");
const CURSOR_DAILY_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/cursor/daily_usage.json");
const CURSOR_BILLING_ITEMS_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/cursor/billing_items.json");
const OPENAI_USAGE_FIXTURE: &str =
    include_str!("../../../../fixtures/providers/openai/usage_completions.json");
const OPENAI_COST_FIXTURE: &str = include_str!("../../../../fixtures/providers/openai/costs.json");

#[derive(Debug)]
pub enum DebugDemoDashboardError {
    Build(String),
    InvalidAnchor,
    Serialize(serde_json::Error),
}

impl fmt::Display for DebugDemoDashboardError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::InvalidAnchor => formatter.write_str(
                "capture anchor must be YYYY-MM-DDTHH:MM:SSZ with representable rebased dates",
            ),
            Self::Build(message) => {
                write!(formatter, "failed to build debug demo dashboard: {message}")
            }
            Self::Serialize(error) => {
                write!(
                    formatter,
                    "failed to serialize debug demo dashboard: {error}"
                )
            }
        }
    }
}

impl StdError for DebugDemoDashboardError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        match self {
            Self::Serialize(error) => Some(error),
            Self::Build(_) | Self::InvalidAnchor => None,
        }
    }
}

/// Builds a full multi-provider dashboard JSON document for debug Mock data.
///
/// Same seed → same snapshot. A new seed (for example each phone refresh) yields
/// different utilization / status combinations while keeping account shapes stable.
pub fn debug_multi_provider_dashboard_json(seed: u64) -> Result<String, DebugDemoDashboardError> {
    debug_multi_provider_dashboard_json_at(seed, None)
}

/// Optional whole-second UTC anchor; omission preserves the historical seeded output.
pub fn debug_multi_provider_dashboard_json_at(
    seed: u64,
    capture_anchor: Option<&str>,
) -> Result<String, DebugDemoDashboardError> {
    let snapshot = debug_multi_provider_dashboard_at(seed, capture_anchor)?;
    serde_json::to_string(&snapshot).map_err(DebugDemoDashboardError::Serialize)
}

pub fn debug_multi_provider_dashboard(
    seed: u64,
) -> Result<DashboardSnapshot, DebugDemoDashboardError> {
    debug_multi_provider_dashboard_at(seed, None)
}

/// Builds dated Mock data through the normal adapters, without consulting a clock.
pub fn debug_multi_provider_dashboard_at(
    seed: u64,
    capture_anchor: Option<&str>,
) -> Result<DashboardSnapshot, DebugDemoDashboardError> {
    let anchor = capture_anchor.map(DemoTime::parse).transpose()?;
    multi_provider_dashboard(seed, anchor, DemoVariant::Debug)
}

/// Builds the public Demo sample JSON at a required whole-second UTC anchor.
pub fn product_demo_dashboard_json_at(
    seed: u64,
    capture_anchor: &str,
) -> Result<String, DebugDemoDashboardError> {
    let snapshot = product_demo_dashboard_at(seed, capture_anchor)?;
    serde_json::to_string(&snapshot).map_err(DebugDemoDashboardError::Serialize)
}

/// Builds the public Demo sample through the normal adapters, without consulting a clock.
///
/// Dates are rebased to the caller's `YYYY-MM-DDTHH:MM:SSZ` anchor, and Cursor Team is
/// included. The Claude plan connection is paused in the Play build, so the canonical
/// `anthropic.plan` source is removed by connection identity before aggregation; totals,
/// status and the watch summary never contain it. The Anthropic Organization source and
/// the other public sources stay. The sample is never [`ProviderStatus::Stale`]: each
/// account keeps the status computed from its readings.
pub fn product_demo_dashboard_at(
    seed: u64,
    capture_anchor: &str,
) -> Result<DashboardSnapshot, DebugDemoDashboardError> {
    let anchor = DemoTime::parse(capture_anchor)?;
    multi_provider_dashboard(seed, Some(anchor), DemoVariant::Product)
}

#[derive(Clone, Copy)]
enum DemoVariant {
    Debug,
    Product,
}

fn multi_provider_dashboard(
    seed: u64,
    anchor: Option<DemoTime>,
    variant: DemoVariant,
) -> Result<DashboardSnapshot, DebugDemoDashboardError> {
    let mut rng = SeedRng(seed);
    let cursor_plan = cursor_plan_account(&mut rng, anchor)?;
    let mut accounts = vec![
        (openai_account(anchor)?, ScrambleMode::Budgets),
        (codex_account(anchor)?, ScrambleMode::Allowances),
        (claude_plan_account(anchor)?, ScrambleMode::Allowances),
        (anthropic_platform_account(anchor)?, ScrambleMode::Budgets),
        (cursor_plan, ScrambleMode::Allowances),
    ];
    // The dated Debug preset omits Cursor Team; the product sample keeps it.
    if anchor.is_none() || matches!(variant, DemoVariant::Product) {
        accounts.push((
            cursor_platform_account(anchor, variant)?,
            ScrambleMode::Budgets,
        ));
    }
    let mut accounts: Vec<_> = accounts
        .into_iter()
        .map(|(account, mode)| scramble_account(&mut rng, account, mode, anchor.is_some(), variant))
        .collect();
    if matches!(variant, DemoVariant::Product) {
        accounts.retain(|account| {
            account.source.origin()
                != SourceOrigin::Connection(ProviderConnectionId::ANTHROPIC_PLAN)
        });
    }

    // Docs preset revision 2 keeps all random draws and unrelated data intact.
    if let (280, Some(anchor), DemoVariant::Debug) = (seed, anchor, variant) {
        for account in &mut accounts {
            match account.source.origin() {
                SourceOrigin::Connection(ProviderConnectionId::OPENAI_PLAN) => {
                    if let Some(window) = account
                        .allowances
                        .iter_mut()
                        .find(|window| window.id == "codex-primary")
                    {
                        window.used_percent = Some(46.0);
                        window.status = percent_status(window.used_percent);
                    }
                }
                SourceOrigin::Connection(ProviderConnectionId::ANTHROPIC_PLAN) => {
                    if let Some(window) = account
                        .allowances
                        .iter_mut()
                        .find(|window| window.id == "claude-five-hour")
                    {
                        window.used_percent = Some(20.0);
                        window.resets_at =
                            Some(DateTimeUtc::from(DemoTime::new(anchor.0 + 18_000)?.stamp()));
                        window.status = percent_status(window.used_percent);
                    }
                }
                SourceOrigin::Connection(ProviderConnectionId::CURSOR_PLAN) => {
                    account
                        .allowances
                        .retain(|meter| meter.id != "cursor-on-demand");
                    for meter in &mut account.allowances {
                        meter.used_percent = match meter.id.as_str() {
                            "cursor-plan-models" => Some(2.0),
                            "cursor-plan-other" => Some(20.0),
                            _ => continue,
                        };
                        meter.status = percent_status(meter.used_percent);
                    }
                }
                _ => continue,
            }
            account.status = worst_status(&account.allowances);
        }
    }

    // Newest fixture stamp keeps relative ordering; seed is what varies content.
    let generated_at = accounts
        .iter()
        .filter_map(|account| account.last_successful_sync_at.as_ref())
        .max_by(|left, right| left.as_str().cmp(right.as_str()))
        .cloned()
        .unwrap_or_else(|| DateTimeUtc::from("2026-07-19T12:00:00Z"));

    Ok(build_dashboard_snapshot(generated_at, accounts))
}

#[derive(Clone, Copy)]
enum ScrambleMode {
    Allowances,
    Budgets,
}

fn scramble_account(
    rng: &mut SeedRng,
    mut account: ProviderSnapshot,
    mode: ScrambleMode,
    preserve_unknowns: bool,
    variant: DemoVariant,
) -> ProviderSnapshot {
    match mode {
        ScrambleMode::Allowances => {
            for allowance in &mut account.allowances {
                if !preserve_unknowns
                    || allowance.used_percent.is_some()
                    || (allowance.source == AllowanceSource::Purchased
                        && allowance.limit.is_none()
                        && allowance.remaining.is_some())
                {
                    scramble_allowance(rng, allowance);
                }
            }
            account.status = worst_status(&account.allowances);
        }
        ScrambleMode::Budgets => {
            scramble_budget(rng, &mut account.today);
            scramble_budget(rng, &mut account.week);
            scramble_budget(rng, &mut account.month);
            account.status = worst_budget_status(&account);
        }
    }

    // Occasional stale chrome lets Debug Mock data exercise the Wear / phone refresh UI.
    // Both variants consume the draw so each seed keeps its values; the product sample is
    // never stale.
    let stale = rng.next_u32() % 11 == 0;
    if stale && matches!(variant, DemoVariant::Debug) {
        account.status = ProviderStatus::Stale;
    }

    account
}

fn scramble_allowance(rng: &mut SeedRng, allowance: &mut AllowanceState) {
    if matches!(allowance.source, AllowanceSource::Purchased) {
        scramble_purchased_credits(rng, allowance);
        return;
    }

    let used_percent = interesting_percent(rng);
    allowance.used_percent = Some(used_percent);
    allowance.status = percent_status(Some(used_percent));

    if let (Some(limit), Some(used)) = (allowance.limit.clone(), allowance.used.as_mut()) {
        // Keep quantity units; approximate used from percent when a limit exists.
        if let Ok(limit_value) = limit.value.parse::<f64>() {
            used.value = format!("{:.2}", limit_value * (used_percent / 100.0).min(1.0));
        }
    }
    if let (Some(limit), Some(remaining)) = (allowance.limit.clone(), allowance.remaining.as_mut())
    {
        if let Ok(limit_value) = limit.value.parse::<f64>() {
            let left = (limit_value * (1.0 - (used_percent / 100.0).min(1.0))).max(0.0);
            remaining.value = format!("{left:.2}");
        }
    }
}

/// Demo purchased limits (Claude Extra / Cursor on-demand).
const DEMO_CREDIT_LIMITS: &[i64] = &[200, 500, 1_000, 2_500, 5_000, 12_000, 25_000];

/// Demo balance-only remaining pools (Codex).
const DEMO_CREDIT_BALANCES: &[i64] = &[0, 80, 320, 500, 1_200, 4_500, 12_500, 48_000];

/// Whole, glanceable purchased credits for Mock data (live Codex may be fractional).
fn scramble_purchased_credits(rng: &mut SeedRng, allowance: &mut AllowanceState) {
    // Match live Codex: unlimited / balance-only meters have no utilization percent.
    if allowance.unlimited {
        allowance.used_percent = None;
        allowance.status = ProviderStatus::Ok;
        return;
    }
    if allowance.limit.is_none() {
        if let Some(remaining) = allowance.remaining.as_mut() {
            *remaining = credits(pick_i64(rng, DEMO_CREDIT_BALANCES));
        }
        allowance.used_percent = None;
        allowance.status = ProviderStatus::Ok;
        return;
    }

    let used_percent = interesting_percent(rng);
    allowance.used_percent = Some(used_percent);
    allowance.status = percent_status(Some(used_percent));

    let limit = pick_i64(rng, DEMO_CREDIT_LIMITS);
    let remaining = ((limit as f64) * (1.0 - (used_percent / 100.0).min(1.0)))
        .round()
        .clamp(0.0, limit as f64) as i64;
    let used = limit - remaining;

    if let Some(slot) = allowance.limit.as_mut() {
        *slot = credits(limit);
    }
    if let Some(slot) = allowance.used.as_mut() {
        *slot = credits(used);
    }
    if let Some(slot) = allowance.remaining.as_mut() {
        *slot = credits(remaining);
    }
}

fn credits(value: i64) -> Quantity {
    Quantity {
        value: value.to_string(),
        unit: QuantityUnit::Credits,
    }
}

fn pick_i64(rng: &mut SeedRng, choices: &[i64]) -> i64 {
    choices[(rng.next_u32() as usize) % choices.len()]
}

fn scramble_budget(rng: &mut SeedRng, budget: &mut BudgetState) {
    let Some((limit, used_percent)) = budget_target(budget, interesting_percent(rng)) else {
        return;
    };
    let spent_units = ((limit.minor_units as f64) * (used_percent / 100.0).min(1.2)).round() as i64;
    let spent = Money::minor_units(spent_units.max(0), limit.currency.clone());
    let projected = budget.projected_total.clone().map(|projected| {
        let bump = ((projected.minor_units as f64) * (0.85 + rng.next_f64() * 0.3)).round() as i64;
        Money::minor_units(bump.max(spent_units), projected.currency)
    });
    *budget = calculate_budget_state(budget.period, Some(spent), Some(limit), projected);
}

/// Ceiling to scramble the budget against, and the draw to scramble with.
///
/// Demo platform accounts are built by the real adapters, and providers report
/// spend but never a budget, so every `limit` arrives as `None` and the budget
/// rings could never fill. Stand in for the local limit a user would set,
/// derived from the fixture's own spend so the invented ceiling stays in scale.
///
/// The draw is clamped only for an invented ceiling: a limit we made up should
/// not also make up an exhausted budget, which `calculate_budget_state` reports
/// as `Error` and which then reads as a real failure on every surface. A real
/// limit still runs the full range.
fn budget_target(budget: &BudgetState, drawn: f64) -> Option<(Money, f64)> {
    match budget.limit.clone() {
        Some(limit) if limit.minor_units > 0 => Some((limit, drawn)),
        _ => {
            let spent = budget.spent.as_ref()?;
            let used_percent = drawn.clamp(5.0, 95.0);
            let units = ((spent.minor_units as f64) * 100.0 / used_percent).round() as i64;
            (units > 0).then(|| {
                (
                    Money::minor_units(units, spent.currency.clone()),
                    used_percent,
                )
            })
        }
    }
}

/// A completed-days source has no spend for a newly started period by design, so
/// only its known periods decide health; with none known it keeps the adapter status.
fn worst_budget_status(account: &ProviderSnapshot) -> ProviderStatus {
    let completed_days = match account.source.origin() {
        SourceOrigin::Connection(id) => {
            connection_capabilities(id).budget_spend_coverage == BudgetSpendCoverage::CompletedDays
        }
        SourceOrigin::Mock | SourceOrigin::UnresolvedLegacy => false,
    };
    let statuses: Vec<_> = [&account.today, &account.week, &account.month]
        .into_iter()
        .filter(|budget| !completed_days || budget.spent.is_some())
        .map(|budget| budget.status)
        .collect();
    if statuses.is_empty() {
        account.status
    } else {
        ProviderStatus::worst(statuses)
    }
}

fn interesting_percent(rng: &mut SeedRng) -> f64 {
    match rng.next_u32() % 10 {
        0 => 0.0,
        1 => 100.0,
        2 => (92.0 + rng.next_f64() * 8.0).min(100.0),
        3 => 80.0 + rng.next_f64() * 15.0,
        4 => 45.0 + rng.next_f64() * 20.0,
        _ => (rng.next_f64() * 100.0 * 10.0).round() / 10.0,
    }
}

fn openai_account(anchor: Option<DemoTime>) -> Result<ProviderSnapshot, DebugDemoDashboardError> {
    let report = json!({
        "accountId": "openai-demo",
        "generatedAt": "2026-07-19T12:00:00Z",
        "todayStart": 1_784_419_200_i64,
        "weekStart": 1_783_900_800_i64,
        "monthStart": 1_782_864_000_i64,
        "usagePages": [OPENAI_USAGE_FIXTURE],
        "costPages": [OPENAI_COST_FIXTURE]
    })
    .to_string();
    openai_provider_snapshot_from_report_json(&dated_report(&report, anchor)?)
        .map(|report| report.provider_snapshot)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))
}

fn codex_account(anchor: Option<DemoTime>) -> Result<ProviderSnapshot, DebugDemoDashboardError> {
    codex_provider_snapshot_from_report_json(&dated_report(CODEX_FIXTURE, anchor)?)
        .map(|report| report.provider_snapshot)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))
}

fn claude_plan_account(
    anchor: Option<DemoTime>,
) -> Result<ProviderSnapshot, DebugDemoDashboardError> {
    let fixture = if anchor.is_some() {
        CLAUDE_FABLE_FIXTURE
    } else {
        CLAUDE_OAUTH_FIXTURE
    };
    claude_provider_snapshot_from_report_json(&dated_report(fixture, anchor)?)
        .map(|report| report.provider_snapshot)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))
}

fn anthropic_platform_account(
    anchor: Option<DemoTime>,
) -> Result<ProviderSnapshot, DebugDemoDashboardError> {
    let report = json!({
        "accountId": "anthropic-demo",
        "generatedAt": "2026-07-19T12:00:00Z",
        "todayStart": "2026-07-19T00:00:00Z",
        "weekStart": "2026-07-13T00:00:00Z",
        "monthStart": "2026-07-01T00:00:00Z",
        "usagePages": [CLAUDE_USAGE_FIXTURE],
        "costPages": [CLAUDE_COST_FIXTURE]
    })
    .to_string();
    let mut report: Value = serde_json::from_str(&dated_report(&report, anchor)?)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))?;
    let captured = DemoTime::parse(
        report["generatedAt"]
            .as_str()
            .ok_or(DebugDemoDashboardError::InvalidAnchor)?,
    )?;
    report["capturedEndMicros"] = json!(captured.0 * 1_000_000);
    let mut costs: Value = serde_json::from_str(
        report["costPages"][0]
            .as_str()
            .ok_or(DebugDemoDashboardError::InvalidAnchor)?,
    )
    .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))?;
    let days = costs["data"]
        .as_array_mut()
        .ok_or(DebugDemoDashboardError::InvalidAnchor)?;
    let start = captured.week_start()?.0.min(captured.month_start(false)?.0);
    // These explicit empty buckets are synthetic coverage, never evidence of live costs.
    // Like the live cost report, they end at the last completed UTC day.
    for seconds in (start..captured.day_start().0).step_by(DAY_SECONDS as usize) {
        let day = DemoTime(seconds).stamp();
        if !days
            .iter()
            .any(|bucket| bucket["starting_at"].as_str() == Some(day.as_str()))
        {
            days.push(json!({
                "starting_at": day,
                "ending_at": DemoTime::new(seconds + DAY_SECONDS)?.stamp(),
                "results": []
            }));
        }
    }
    report["costPages"] = json!([costs.to_string()]);
    anthropic_provider_snapshot_from_report_json(&report.to_string())
        .map(|report| report.provider_snapshot)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))
}

fn cursor_plan_account(
    rng: &mut SeedRng,
    anchor: Option<DemoTime>,
) -> Result<ProviderSnapshot, DebugDemoDashboardError> {
    let mut value: serde_json::Value = serde_json::from_str(CURSOR_PLAN_FIXTURE)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))?;
    // Occasionally drop pool meters so the older single "Plan usage" bar appears;
    // percent values are always applied later by scramble_allowance.
    if rng.next_u32() % 5 == 0 && anchor.is_none() {
        if let Some(plan) = value
            .pointer_mut("/individualUsage/plan")
            .and_then(|node| node.as_object_mut())
        {
            plan.remove("autoPercentUsed");
            plan.remove("apiPercentUsed");
            plan.insert("totalPercentUsed".into(), json!(50.0));
        }
    }
    cursor_plan_snapshot_from_report_json(&dated_report(&value.to_string(), anchor)?)
        .map(|report| report.provider_snapshot)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))
}

/// Capture instant of the bundled Cursor Team report.
const CURSOR_TEAM_CAPTURE: &str = "2026-07-19T12:00:00Z";

fn cursor_platform_account(
    anchor: Option<DemoTime>,
    variant: DemoVariant,
) -> Result<ProviderSnapshot, DebugDemoDashboardError> {
    cursor_platform_snapshot_from_report_json(&cursor_platform_report(anchor, variant)?)
        .map(|report| report.provider_snapshot)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))
}

fn cursor_platform_report(
    anchor: Option<DemoTime>,
    variant: DemoVariant,
) -> Result<String, DebugDemoDashboardError> {
    let report = json!({
        "accountId": "cursor-team-demo",
        "generatedAt": CURSOR_TEAM_CAPTURE,
        "requestStartMs": 1782864000000_i64,
        "endExclusiveMs": 1784462400000_i64,
        "todayStartMs": 1784419200000_i64,
        "weekStartMs": 1783900800000_i64,
        "monthStartMs": 1782864000000_i64,
        "dailyUsagePages": [CURSOR_DAILY_FIXTURE],
        "billingItemPages": [CURSOR_BILLING_ITEMS_FIXTURE]
    })
    .to_string();
    let report = dated_report(&report, anchor)?;
    match anchor {
        Some(anchor) => rebase_billing_items(&report, anchor, variant),
        None => Ok(report),
    }
}

/// Places Product billing items at UTC day starts so spend is stable within a day.
/// Debug items keep their offsets from capture. Both use the rebased request range.
fn rebase_billing_items(
    report: &str,
    anchor: DemoTime,
    variant: DemoVariant,
) -> Result<String, DebugDemoDashboardError> {
    use DebugDemoDashboardError::InvalidAnchor;
    let build = |error: serde_json::Error| DebugDemoDashboardError::Build(error.to_string());
    let mut report: Value = serde_json::from_str(report).map_err(build)?;
    let mut page: Value = serde_json::from_str(CURSOR_BILLING_ITEMS_FIXTURE).map_err(build)?;
    let original = DemoTime::parse(CURSOR_TEAM_CAPTURE)?;
    let start = report["requestStartMs"].as_i64().ok_or(InvalidAnchor)?;
    let end = report["endExclusiveMs"].as_i64().ok_or(InvalidAnchor)?;
    let delta = match variant {
        DemoVariant::Debug => anchor.0 - original.0,
        DemoVariant::Product => anchor.day_start().0 - original.day_start().0,
    } * 1000;
    let mut kept = Vec::new();
    for mut item in page["data"].as_array_mut().ok_or(InvalidAnchor)?.drain(..) {
        let (seconds, millis) = item["eventTime"]
            .as_str()
            .and_then(|stamp| stamp.strip_suffix('Z')?.split_once('.'))
            .ok_or(InvalidAnchor)?;
        let event = DemoTime::parse(&format!("{seconds}Z"))?;
        let fraction = millis.parse::<i64>().map_err(|_| InvalidAnchor)?;
        let millis = match variant {
            DemoVariant::Debug => event.0 * 1000 + fraction,
            DemoVariant::Product => event.day_start().0 * 1000,
        } + delta;
        if (start..end).contains(&millis) {
            let stamp = DemoTime::new(millis.div_euclid(1000))?.stamp();
            item["eventTime"] = json!(format!("{}.{:03}Z", &stamp[..19], millis.rem_euclid(1000)));
            kept.push(item);
        }
    }
    page["data"] = json!(kept);
    report["billingItemPages"] = if start == end {
        json!([])
    } else {
        json!([page.to_string()])
    };
    Ok(report.to_string())
}

const DAY_SECONDS: i64 = 86_400;

/// Gregorian UTC arithmetic confined to the debug producer (no clock or dependency).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct DemoTime(i64);

impl DemoTime {
    fn new(seconds: i64) -> Result<Self, DebugDemoDashboardError> {
        if !(-62_135_596_800..=253_402_300_799).contains(&seconds) {
            return Err(DebugDemoDashboardError::InvalidAnchor);
        }
        Ok(Self(seconds))
    }

    fn parse(value: &str) -> Result<Self, DebugDemoDashboardError> {
        if value.len() != 20 || !value.is_ascii() {
            return Err(DebugDemoDashboardError::InvalidAnchor);
        }
        let number = |range: std::ops::Range<usize>| {
            value[range]
                .parse::<i64>()
                .map_err(|_| DebugDemoDashboardError::InvalidAnchor)
        };
        let (year, month, day) = (number(0..4)?, number(5..7)?, number(8..10)?);
        let (hour, minute, second) = (number(11..13)?, number(14..16)?, number(17..19)?);
        if !(1..=12).contains(&month)
            || !(1..=31).contains(&day)
            || !(0..24).contains(&hour)
            || !(0..60).contains(&minute)
            || !(0..60).contains(&second)
        {
            return Err(DebugDemoDashboardError::InvalidAnchor);
        }
        let parsed = Self::new(
            Self::days(year, month, day) * DAY_SECONDS + hour * 3_600 + minute * 60 + second,
        )?;
        if parsed.stamp() != value {
            return Err(DebugDemoDashboardError::InvalidAnchor);
        }
        Ok(parsed)
    }

    fn days(year: i64, month: i64, day: i64) -> i64 {
        let year = year - i64::from(month <= 2);
        let era = year.div_euclid(400);
        let year_of_era = year - era * 400;
        let month = month + if month > 2 { -3 } else { 9 };
        let day_of_year = (153 * month + 2) / 5 + day - 1;
        era * 146_097 + year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year
            - 719_468
    }

    fn civil(self) -> (i64, i64, i64) {
        let days = self.0.div_euclid(DAY_SECONDS) + 719_468;
        let era = days.div_euclid(146_097);
        let day_of_era = days - era * 146_097;
        let year_of_era =
            (day_of_era - day_of_era / 1_460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
        let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
        let month_prime = (5 * day_of_year + 2) / 153;
        let day = day_of_year - (153 * month_prime + 2) / 5 + 1;
        let month = month_prime + if month_prime < 10 { 3 } else { -9 };
        (year_of_era + era * 400 + i64::from(month <= 2), month, day)
    }

    fn stamp(self) -> String {
        let (year, month, day) = self.civil();
        let clock = self.0.rem_euclid(DAY_SECONDS);
        format!(
            "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
            clock / 3_600,
            clock % 3_600 / 60,
            clock % 60
        )
    }

    fn day_start(self) -> Self {
        Self(self.0.div_euclid(DAY_SECONDS) * DAY_SECONDS)
    }

    fn week_start(self) -> Result<Self, DebugDemoDashboardError> {
        Self::new(
            self.day_start().0 - (self.0.div_euclid(DAY_SECONDS) + 3).rem_euclid(7) * DAY_SECONDS,
        )
    }

    fn month_start(self, next: bool) -> Result<Self, DebugDemoDashboardError> {
        let (mut year, mut month, _) = self.civil();
        if next {
            month += 1;
            if month == 13 {
                year += 1;
                month = 1;
            }
        }
        Self::new(Self::days(year, month, 1) * DAY_SECONDS)
    }
}

fn dated_report(raw: &str, anchor: Option<DemoTime>) -> Result<String, DebugDemoDashboardError> {
    let Some(anchor) = anchor else {
        return Ok(raw.to_string());
    };
    let mut report: Value = serde_json::from_str(raw)
        .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))?;
    let original = DemoTime::parse(
        report["generatedAt"]
            .as_str()
            .ok_or(DebugDemoDashboardError::InvalidAnchor)?,
    )?;
    rebase_fields(&mut report, anchor, original)?;
    Ok(report.to_string())
}

// Only temporal fields in the bundled reports are rewritten. Calendar buckets move
// by whole days; rolling resets retain elapsed time relative to their own report.
fn rebase_fields(
    node: &mut Value,
    anchor: DemoTime,
    original: DemoTime,
) -> Result<(), DebugDemoDashboardError> {
    match node {
        Value::Array(values) => {
            for value in values {
                rebase_fields(value, anchor, original)?;
            }
        }
        Value::Object(fields) => {
            for (key, value) in fields {
                if value.is_null() {
                    continue;
                }
                let day_delta = anchor.day_start().0 - original.day_start().0;
                let shifted = |seconds: i64, delta: i64| {
                    DemoTime::new(
                        seconds
                            .checked_add(delta)
                            .ok_or(DebugDemoDashboardError::InvalidAnchor)?,
                    )
                };
                match key.as_str() {
                    "generatedAt" => *value = json!(anchor.stamp()),
                    "endExclusiveMs" => *value = json!(anchor.0 * 1000),
                    "todayStartMs" | "weekStartMs" | "monthStartMs" | "requestStartMs" => {
                        let start = match key.as_str() {
                            "todayStartMs" => anchor.day_start(),
                            "weekStartMs" => anchor.week_start()?,
                            "monthStartMs" => anchor.month_start(false)?,
                            _ => DemoTime(anchor.week_start()?.0.min(anchor.month_start(false)?.0)),
                        };
                        *value = json!(start.0 * 1000);
                    }
                    "todayStart" | "weekStart" | "monthStart" => {
                        let start = match key.as_str() {
                            "todayStart" => anchor.day_start(),
                            "weekStart" => anchor.week_start()?,
                            _ => anchor.month_start(false)?,
                        };
                        *value = if value.is_number() {
                            json!(start.0)
                        } else {
                            json!(start.stamp())
                        };
                    }
                    "billingCycleStart" | "billingCycleEnd" => {
                        *value = json!(anchor.month_start(key == "billingCycleEnd")?.stamp())
                    }
                    "resetsAt" | "start_time" | "end_time" | "date" => {
                        let scale = if key == "date" { 1_000 } else { 1 };
                        let seconds = value
                            .as_i64()
                            .ok_or(DebugDemoDashboardError::InvalidAnchor)?;
                        let delta = if key == "resetsAt" {
                            anchor.0 - original.0
                        } else {
                            day_delta
                        };
                        *value = json!(
                            shifted(seconds / scale, delta)?.0 * scale + seconds.rem_euclid(scale)
                        );
                    }
                    "resets_at" | "starting_at" | "ending_at" | "startDate" | "day" => {
                        let raw = value
                            .as_str()
                            .ok_or(DebugDemoDashboardError::InvalidAnchor)?;
                        let date_only = matches!(key.as_str(), "startDate" | "day");
                        let stamp = if date_only {
                            format!("{raw}T00:00:00Z")
                        } else if let Some(utc) = raw.strip_suffix("+00:00") {
                            format!("{utc}Z")
                        } else {
                            raw.to_string()
                        };
                        let delta = if key == "resets_at" {
                            anchor.0 - original.0
                        } else {
                            day_delta
                        };
                        let stamp = shifted(DemoTime::parse(&stamp)?.0, delta)?.stamp();
                        *value = json!(if date_only { &stamp[..10] } else { &stamp });
                    }
                    "usagePages" | "costPages" | "dailyUsagePages" => {
                        for page in value
                            .as_array_mut()
                            .ok_or(DebugDemoDashboardError::InvalidAnchor)?
                        {
                            let mut parsed: Value = serde_json::from_str(
                                page.as_str()
                                    .ok_or(DebugDemoDashboardError::InvalidAnchor)?,
                            )
                            .map_err(|error| DebugDemoDashboardError::Build(error.to_string()))?;
                            rebase_fields(&mut parsed, anchor, original)?;
                            *page = json!(parsed.to_string());
                        }
                    }
                    _ => rebase_fields(value, anchor, original)?,
                }
            }
        }
        _ => {}
    }
    Ok(())
}

/// Tiny deterministic PRNG — no extra crate dependency.
struct SeedRng(u64);

impl SeedRng {
    fn next_u32(&mut self) -> u32 {
        self.0 = self.0.wrapping_mul(6364136223846793005).wrapping_add(1);
        (self.0 >> 33) as u32
    }

    fn next_f64(&mut self) -> f64 {
        f64::from(self.next_u32()) / f64::from(u32::MAX)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ward_pulse_core::model::{BudgetPeriod, ProviderKind};

    /// Providers never report a budget, so without a stand-in limit every budget
    /// ring stays unavailable and the demo cannot exercise them at all.
    #[test]
    fn platform_budgets_get_a_percentage_to_show() {
        let snapshot = debug_multi_provider_dashboard(42).expect("demo dashboard");
        let mut checked = 0;
        for account in &snapshot.accounts {
            for state in [&account.today, &account.week, &account.month] {
                // Spend without a percentage is the state that hid the rings. A
                // period without complete evidence stays absent on purpose.
                if state.spent.is_none() {
                    continue;
                }
                checked += 1;
                assert!(
                    state.used_percent.is_some(),
                    "{:?} {:?} has spend but no percentage",
                    account.source.provider().legacy_provider(),
                    state.period
                );
            }
        }
        assert!(
            checked >= 4,
            "too few spend-reporting periods to prove anything"
        );
    }

    /// A budget at 100% is reported as `Error` and reads as a real failure on
    /// the dashboard, the watch and the widget — which the demo must never
    /// stage. Every ceiling here is invented, since no provider reports one, so
    /// the clamp in `budget_target` has to hold for every account.
    #[test]
    fn demo_budgets_never_read_as_exhausted() {
        for seed in 0..24 {
            let snapshot = debug_multi_provider_dashboard(seed).expect("demo dashboard");
            for account in &snapshot.accounts {
                for state in [&account.today, &account.week, &account.month] {
                    let Some(percent) = state.used_percent else {
                        continue;
                    };
                    assert!(
                        percent < 100.0,
                        "seed {seed}: {:?} {:?} drew {percent}",
                        account.source.provider().legacy_provider(),
                        state.period
                    );
                }
            }
        }
    }

    #[test]
    fn builds_all_live_provider_kinds() {
        let snapshot = debug_multi_provider_dashboard(42).expect("demo dashboard");
        let kinds: Vec<_> = snapshot
            .accounts
            .iter()
            .map(|account| account.source.provider().legacy_provider())
            .collect();
        assert!(kinds.contains(&ProviderKind::OpenAi));
        assert!(kinds.contains(&ProviderKind::Codex));
        assert!(kinds.contains(&ProviderKind::Claude));
        assert!(kinds.contains(&ProviderKind::Cursor));
        assert!(!kinds.contains(&ProviderKind::Mock));
        assert!(snapshot.accounts.len() >= 5);
    }

    #[test]
    fn same_seed_is_stable() {
        let left = debug_multi_provider_dashboard_json(7).expect("left");
        let right = debug_multi_provider_dashboard_json(7).expect("right");
        assert_eq!(left, right);
        assert_eq!(
            left,
            debug_multi_provider_dashboard_json_at(7, None).unwrap()
        );
        let snapshot: DashboardSnapshot = serde_json::from_str(&left).unwrap();
        assert_eq!(snapshot.accounts.len(), 6);
        let anthropic = snapshot
            .accounts
            .iter()
            .find(|account| account.source.explicit_connection() == Some("anthropic.platform"))
            .unwrap();
        // Anthropic declares no Today and counts Week and Month through yesterday.
        assert_eq!(anthropic.today.spent, None);
        for budget in [&anthropic.week, &anthropic.month] {
            assert!(budget.spent.is_some());
        }
        assert_eq!(
            anthropic
                .budget_coverage_end_exclusive
                .as_ref()
                .map(DateTimeUtc::as_str),
            Some("2026-07-19T00:00:00Z")
        );
        let cursor = snapshot
            .accounts
            .iter()
            .find(|account| account.source.explicit_connection() == Some("cursor.platform"))
            .unwrap();
        for budget in [&cursor.today, &cursor.week, &cursor.month] {
            assert!(budget.spent.is_some());
            assert!(budget.used_percent.is_some());
        }

        let unanchored = debug_multi_provider_dashboard(280).unwrap();
        assert_eq!(
            unanchored,
            debug_multi_provider_dashboard_at(280, None).unwrap()
        );
        assert_eq!(
            unanchored
                .accounts
                .iter()
                .map(|account| account.source.explicit_connection().unwrap())
                .collect::<Vec<_>>(),
            vec![
                "openai.platform",
                "openai.plan",
                "anthropic.plan",
                "anthropic.platform",
                "cursor.plan",
                "cursor.platform",
            ]
        );
        for (snapshot, five_hour_reset) in [
            (unanchored, Some("2026-07-19T17:00:00Z")),
            (
                debug_multi_provider_dashboard_at(281, Some("2026-11-02T12:00:00Z")).unwrap(),
                None,
            ),
        ] {
            let claude = snapshot
                .accounts
                .iter()
                .find(|account| account.source.explicit_connection() == Some("anthropic.plan"))
                .unwrap();
            assert_eq!(
                claude
                    .allowances
                    .iter()
                    .find(|window| window.id == "claude-five-hour")
                    .unwrap()
                    .resets_at
                    .as_ref()
                    .map(|reset| reset.as_str()),
                five_hour_reset
            );
            let cursor = snapshot
                .accounts
                .iter()
                .find(|account| account.source.explicit_connection() == Some("cursor.plan"))
                .unwrap();
            assert_eq!(
                cursor
                    .allowances
                    .iter()
                    .find(|meter| meter.id == "cursor-on-demand")
                    .unwrap()
                    .source,
                AllowanceSource::Purchased
            );
        }
    }

    #[test]
    fn cursor_rebasing_preserves_billing_and_calendar_meaning() {
        // Rows move with the capture time and those before the request start are clipped;
        // a zero-length range carries no pages and unelapsed periods stay unknown.
        for (anchor, pages, spent) in [
            (
                "2026-08-01T00:00:00Z",
                vec![vec![
                    "2026-07-31T23:00:00.000Z",
                    "2026-07-31T23:00:00.000Z",
                    "2026-07-31T23:00:00.000Z",
                    "2026-07-31T22:00:00.000Z",
                ]],
                [None, Some(20), None],
            ),
            (
                "2027-01-01T12:00:00Z",
                vec![vec![
                    "2027-01-01T11:00:00.000Z",
                    "2027-01-01T11:00:00.000Z",
                    "2027-01-01T11:00:00.000Z",
                    "2027-01-01T10:00:00.000Z",
                ]],
                [Some(20); 3],
            ),
            ("2026-06-01T00:00:00Z", vec![], [None; 3]),
        ] {
            let time = DemoTime::parse(anchor).unwrap();
            let report: Value = serde_json::from_str(
                &cursor_platform_report(Some(time), DemoVariant::Debug).unwrap(),
            )
            .unwrap();
            let mut emitted = Vec::new();
            for page in report["billingItemPages"].as_array().unwrap() {
                let page: Value = serde_json::from_str(page.as_str().unwrap()).unwrap();
                assert_eq!(page["pagination"], json!({"hasMore": false}));
                emitted.push(
                    page["data"]
                        .as_array()
                        .unwrap()
                        .iter()
                        .map(|item| item["eventTime"].as_str().unwrap().to_string())
                        .collect::<Vec<_>>(),
                );
            }
            assert_eq!(emitted, pages, "{anchor}");
            let cursor = cursor_platform_account(Some(time), DemoVariant::Debug).unwrap();
            assert_eq!(
                cursor.last_successful_sync_at.as_ref().unwrap().as_str(),
                anchor
            );
            assert_eq!(
                [&cursor.today, &cursor.week, &cursor.month]
                    .map(|budget| budget.spent.as_ref().map(|money| money.minor_units)),
                spent,
                "{anchor}"
            );
            assert_eq!(
                cursor
                    .buckets
                    .iter()
                    .map(|bucket| bucket.requests)
                    .collect::<Vec<_>>(),
                vec![Some(45), Some(64)]
            );
            assert!(cursor.model_breakdown.is_empty());
        }
    }

    #[test]
    fn product_cursor_billing_uses_utc_day_starts_inside_the_report_window() {
        for (anchor, expected) in [
            (
                "2026-12-19T00:00:00Z",
                vec!["2026-12-13T00:00:00.000Z", "2026-12-01T00:00:00.000Z"],
            ),
            ("2027-01-01T00:30:00Z", vec!["2027-01-01T00:00:00.000Z"; 4]),
        ] {
            let time = DemoTime::parse(anchor).unwrap();
            let report: Value = serde_json::from_str(
                &cursor_platform_report(Some(time), DemoVariant::Product).unwrap(),
            )
            .unwrap();
            let page: Value =
                serde_json::from_str(report["billingItemPages"][0].as_str().unwrap()).unwrap();
            let events: Vec<_> = page["data"]
                .as_array()
                .unwrap()
                .iter()
                .map(|item| item["eventTime"].as_str().unwrap())
                .collect();
            assert_eq!(events, expected, "{anchor}");
        }
    }

    #[test]
    fn different_seeds_diverge() {
        let left = debug_multi_provider_dashboard_json(1).expect("left");
        let right = debug_multi_provider_dashboard_json(2).expect("right");
        assert_ne!(left, right);
    }

    #[test]
    fn dated_healthy_scenario() {
        // Complete anchored scenario; other seeds may still produce problems.
        let anchor = "2026-11-02T12:00:00Z";
        let snapshot = debug_multi_provider_dashboard_at(280, Some(anchor)).unwrap();
        assert_eq!(
            snapshot,
            debug_multi_provider_dashboard_at(280, Some(anchor)).unwrap()
        );
        assert_ne!(
            snapshot,
            debug_multi_provider_dashboard_at(281, Some(anchor)).unwrap()
        );
        assert_eq!(
            snapshot
                .accounts
                .iter()
                .map(|account| (
                    account.account_id.as_str(),
                    account.source.explicit_connection()
                ))
                .collect::<Vec<_>>(),
            vec![
                ("openai-demo", Some("openai.platform")),
                ("codex-local", Some("openai.plan")),
                ("claude-local", Some("anthropic.plan")),
                ("anthropic-demo", Some("anthropic.platform")),
                ("cursor-local", Some("cursor.plan")),
            ]
        );
        assert_eq!(
            snapshot
                .accounts
                .iter()
                .map(|account| account
                    .allowances
                    .iter()
                    .map(|meter| meter.id.as_str())
                    .collect::<Vec<_>>())
                .collect::<Vec<_>>(),
            vec![
                vec![],
                vec!["codex-primary", "codex-purchased-credits"],
                vec![
                    "claude-five-hour",
                    "claude-seven-day",
                    "claude-seven-day-fable"
                ],
                vec![],
                vec!["cursor-plan-models", "cursor-plan-other"],
            ]
        );
        assert_eq!(snapshot.overall_status, ProviderStatus::Ok);
        assert_eq!(snapshot.watch_summary.status, ProviderStatus::Ok);
        for account in &snapshot.accounts {
            assert_eq!(account.status, ProviderStatus::Ok, "{}", account.account_id);
            for allowance in &account.allowances {
                assert_eq!(allowance.status, ProviderStatus::Ok, "{}", allowance.id);
            }
            // On a Monday, completed-day Anthropic spend has only Month: Today is not
            // declared and the new Week has no completed day yet.
            let completed_days = account.source.explicit_connection() == Some("anthropic.platform");
            for budget in [&account.today, &account.week, &account.month] {
                assert!(budget.projected_total.is_none());
                let known = account.allowances.is_empty()
                    && (!completed_days || budget.period == BudgetPeriod::Month);
                for amount in [&budget.spent, &budget.limit, &budget.remaining] {
                    if known {
                        let money = amount.as_ref().expect("known reporting Money");
                        assert_eq!(money.currency.as_str(), "USD");
                        assert!(money.minor_units >= 0);
                    } else {
                        assert!(amount.is_none(), "{}", account.account_id);
                    }
                }
            }
        }
        assert_eq!(
            snapshot.accounts[0].today.spent,
            Some(Money::minor_units(50, "USD"))
        );
        let allowance = |id: &str| {
            snapshot
                .accounts
                .iter()
                .flat_map(|account| &account.allowances)
                .find(|value| value.id == id)
                .unwrap()
        };
        for (id, used) in [
            ("codex-primary", 46.0),
            ("claude-five-hour", 20.0),
            ("claude-seven-day", 30.6),
            ("claude-seven-day-fable", 36.9),
            ("cursor-plan-models", 2.0),
            ("cursor-plan-other", 20.0),
        ] {
            let meter = allowance(id);
            assert_eq!(meter.source, AllowanceSource::Plan);
            assert_eq!(meter.status, ProviderStatus::Ok);
            assert!((meter.used_percent.unwrap() - used).abs() < 1e-9);
            assert!(!meter.unlimited);
            assert_eq!(
                (&meter.used, &meter.limit, &meter.remaining),
                (&None, &None, &None)
            );
        }
        // Ordinary Claude collapse excludes Fable and picks the most-used window.
        let weekly = allowance("claude-seven-day");
        for window in snapshot.accounts[2].allowances.iter().filter(|window| {
            window.source == AllowanceSource::Plan
                && window.id != weekly.id
                && window.id != "claude-seven-day-fable"
        }) {
            assert!(weekly.used_percent.unwrap() > window.used_percent.unwrap());
        }
        assert!(
            allowance("claude-seven-day-fable").used_percent.unwrap()
                > weekly.used_percent.unwrap()
        );

        let time = DemoTime::parse(anchor).unwrap();
        for (id, minutes, offset) in [
            ("claude-five-hour", 300, 18_000),
            ("claude-seven-day", 10_080, 633_600),
            ("claude-seven-day-fable", 10_080, 633_600),
            ("codex-primary", 10_080, 597_337),
        ] {
            let meter = allowance(id);
            assert_eq!(meter.window_minutes, Some(minutes));
            let reset = DemoTime::parse(meter.resets_at.as_ref().unwrap().as_str()).unwrap();
            assert_eq!(reset.0 - time.0, offset, "{id}");
        }
        for id in ["cursor-plan-models", "cursor-plan-other"] {
            let meter = allowance(id);
            assert!(meter.window_minutes.is_none());
            assert_eq!(
                meter.resets_at.as_ref().unwrap().as_str(),
                "2026-12-01T00:00:00Z"
            );
        }
        let purchased = allowance("codex-purchased-credits");
        assert_eq!(purchased.source, AllowanceSource::Purchased);
        assert!(!purchased.unlimited);
        assert_eq!(purchased.remaining, Some(credits(1_200)));
        assert!(purchased.used.is_none());
        assert!(purchased.window_minutes.is_none());
        assert_eq!(
            (
                purchased.used_percent,
                &purchased.limit,
                &purchased.resets_at
            ),
            (None, &None, &None)
        );

        // On the first of the month, the new Month has no completed day either.
        let snapshot =
            debug_multi_provider_dashboard_at(280, Some("2026-12-01T12:00:00Z")).unwrap();
        let anthropic = snapshot
            .accounts
            .iter()
            .find(|account| account.source.explicit_connection() == Some("anthropic.platform"))
            .unwrap();
        assert_eq!(
            (
                anthropic.status,
                snapshot.overall_status,
                snapshot.watch_summary.status
            ),
            (ProviderStatus::Ok, ProviderStatus::Ok, ProviderStatus::Ok)
        );
        for budget in [&anthropic.today, &anthropic.week, &anthropic.month] {
            let empty = budget.period != BudgetPeriod::Week;
            assert_eq!(
                [&budget.spent, &budget.limit, &budget.remaining].map(Option::is_none),
                [empty; 3],
                "{:?}",
                budget.period
            );
        }
    }

    #[test]
    fn dated_reports_keep_calendar_buckets_and_rolling_offsets() {
        let baseline = debug_multi_provider_dashboard(280).unwrap();
        for (anchor, day, week, month, next_month) in [
            (
                "2028-02-29T23:59:59Z",
                "2028-02-29",
                "2028-02-28",
                "2028-02-01",
                "2028-03-01",
            ),
            (
                "2027-01-01T00:00:00Z",
                "2027-01-01",
                "2026-12-28",
                "2027-01-01",
                "2027-02-01",
            ),
            (
                "2026-11-02T12:00:00Z",
                "2026-11-02",
                "2026-11-02",
                "2026-11-01",
                "2026-12-01",
            ),
        ] {
            let time = DemoTime::parse(anchor).unwrap();
            assert_eq!(
                time.week_start().unwrap().stamp(),
                format!("{week}T00:00:00Z")
            );
            assert_eq!(
                time.month_start(false).unwrap().stamp(),
                format!("{month}T00:00:00Z")
            );
            let snapshot = debug_multi_provider_dashboard_at(280, Some(anchor)).unwrap();
            assert_eq!(snapshot.generated_at.as_str(), anchor);
            for (account, previous) in snapshot.accounts.iter().zip(&baseline.accounts) {
                assert_eq!(
                    account.last_successful_sync_at.as_ref().unwrap().as_str(),
                    anchor
                );
                let anthropic = account.source.explicit_connection() == Some("anthropic.platform");
                let history: Vec<_> = account
                    .buckets
                    .iter()
                    .filter(|bucket| !anthropic || bucket.input_tokens.is_some())
                    .collect();
                let old_history: Vec<_> = previous
                    .buckets
                    .iter()
                    .filter(|bucket| !anthropic || bucket.input_tokens.is_some())
                    .collect();
                assert_eq!(history.len(), old_history.len());
                for (bucket, old_bucket) in history.iter().zip(&old_history) {
                    let start = DemoTime::parse(bucket.start_at.as_str()).unwrap();
                    let old_start = DemoTime::parse(old_bucket.start_at.as_str()).unwrap();
                    let old_sync = DemoTime::parse(
                        previous.last_successful_sync_at.as_ref().unwrap().as_str(),
                    )
                    .unwrap();
                    assert_eq!(
                        start.0 - old_start.0,
                        time.day_start().0 - old_sync.day_start().0,
                        "{:?} history",
                        account.source.explicit_connection()
                    );
                    assert_eq!(bucket.input_tokens, old_bucket.input_tokens);
                    assert_eq!(bucket.cached_tokens, old_bucket.cached_tokens);
                }
                for bucket in &account.buckets {
                    let start = DemoTime::parse(bucket.start_at.as_str()).unwrap();
                    let end = DemoTime::parse(bucket.end_at.as_str()).unwrap();
                    assert_eq!(start.0.rem_euclid(DAY_SECONDS), 0);
                    assert_eq!(end.0 - start.0, DAY_SECONDS);
                    assert!(start.0 <= time.day_start().0);
                }
                if anthropic {
                    let start = time
                        .week_start()
                        .unwrap()
                        .0
                        .min(time.month_start(false).unwrap().0);
                    let covered = account
                        .buckets
                        .iter()
                        .filter(|bucket| bucket.cost.is_some())
                        .count();
                    assert_eq!(covered as i64, (time.day_start().0 - start) / DAY_SECONDS);
                }
                for meter in &account.allowances {
                    if meter.id == "claude-five-hour" {
                        assert_eq!(meter.window_minutes, Some(300));
                        let reset =
                            DemoTime::parse(meter.resets_at.as_ref().unwrap().as_str()).unwrap();
                        assert_eq!(reset.0 - time.0, 18_000);
                    } else if meter.id == "codex-primary" {
                        assert_eq!(meter.window_minutes, Some(10_080));
                        let reset =
                            DemoTime::parse(meter.resets_at.as_ref().unwrap().as_str()).unwrap();
                        assert_eq!(reset.0 - time.0, 1_785_059_737 - 1_784_462_400);
                    } else if meter.id == "claude-seven-day" || meter.id == "claude-seven-day-fable"
                    {
                        assert_eq!(meter.window_minutes, Some(10_080));
                        let reset =
                            DemoTime::parse(meter.resets_at.as_ref().unwrap().as_str()).unwrap();
                        assert_eq!(reset.0 - time.0, 7 * DAY_SECONDS + 8 * 3_600);
                    } else if meter.id.starts_with("cursor-") {
                        assert_eq!(
                            meter.resets_at.as_ref().unwrap().as_str(),
                            format!("{next_month}T00:00:00Z")
                        );
                    }
                }
            }
            // These un-scrambled adapters must calculate periods from the rebased history.
            for account in [
                openai_account(Some(time)).unwrap(),
                anthropic_platform_account(Some(time)).unwrap(),
            ] {
                for (state, start) in [
                    (&account.today, day),
                    (&account.week, week),
                    (&account.month, month),
                ] {
                    let start = format!("{start}T00:00:00Z");
                    let cents: i64 = account
                        .buckets
                        .iter()
                        .filter(|bucket| bucket.start_at.as_str() >= start.as_str())
                        .filter_map(|bucket| bucket.cost.as_ref())
                        .map(|cost| cost.minor_units)
                        .sum();
                    // Completed-day spend has no Today and nothing for a period
                    // that starts at the cutoff.
                    let empty = account.source.explicit_connection() == Some("anthropic.platform")
                        && (state.period == BudgetPeriod::Today
                            || DemoTime::parse(&start).unwrap().0 >= time.day_start().0);
                    assert_eq!(
                        state.spent.as_ref().map(|spent| spent.minor_units),
                        (!empty).then_some(cents)
                    );
                }
            }
        }
    }

    const PRODUCT_CONNECTIONS: [&str; 5] = [
        "openai.platform",
        "openai.plan",
        "anthropic.platform",
        "cursor.plan",
        "cursor.platform",
    ];

    fn connections(snapshot: &DashboardSnapshot) -> Vec<&str> {
        snapshot
            .accounts
            .iter()
            .map(|account| account.source.explicit_connection().unwrap())
            .collect()
    }

    #[test]
    fn product_sample_excludes_the_claude_plan_before_aggregation() {
        let anchor = "2026-11-02T12:00:00Z";
        let mut claude_would_change_status = false;
        for seed in (0..48).chain([280]) {
            let snapshot = product_demo_dashboard_at(seed, anchor).unwrap();
            assert_eq!(snapshot, product_demo_dashboard_at(seed, anchor).unwrap());
            assert_eq!(
                serde_json::to_string(&snapshot).unwrap(),
                product_demo_dashboard_json_at(seed, anchor).unwrap()
            );
            assert_eq!(connections(&snapshot), PRODUCT_CONNECTIONS, "seed {seed}");
            assert!(snapshot
                .accounts
                .iter()
                .flat_map(|account| &account.allowances)
                .all(|meter| !meter.id.starts_with("claude-")));
            // Totals, status and the watch summary come only from the listed sources.
            assert_eq!(
                snapshot,
                build_dashboard_snapshot(snapshot.generated_at.clone(), snapshot.accounts.clone()),
                "seed {seed}"
            );

            let debug = debug_multi_provider_dashboard_at(seed, Some(anchor)).unwrap();
            let claude = debug
                .accounts
                .iter()
                .find(|account| account.source.explicit_connection() == Some("anthropic.plan"))
                .unwrap();
            claude_would_change_status |=
                ProviderStatus::worst([snapshot.overall_status, claude.status])
                    != snapshot.overall_status;
            let cursor_on_demand = snapshot.accounts[3]
                .allowances
                .iter()
                .any(|meter| meter.id == "cursor-on-demand");
            if seed == 280 {
                // The Debug docs preset never reaches the product sample.
                assert!(cursor_on_demand);
                continue;
            }
            // Shared sources keep the dated Debug draws; Cursor Team draws last.
            let shared: Vec<_> = debug
                .accounts
                .iter()
                .filter(|account| account.source.explicit_connection() != Some("anthropic.plan"))
                .collect();
            assert_eq!(shared.len(), 4, "seed {seed}");
            for (product, debug) in snapshot.accounts[..4].iter().zip(shared) {
                let mut product = product.clone();
                // Only Debug applies its stale draw; every other field still matches.
                if debug.status == ProviderStatus::Stale {
                    product.status = ProviderStatus::Stale;
                }
                assert_eq!(&product, debug, "seed {seed}");
            }
        }
        assert!(
            claude_would_change_status,
            "no seed proves the Claude plan stays out of the status"
        );
        assert_ne!(
            product_demo_dashboard_at(1, anchor).unwrap(),
            product_demo_dashboard_at(2, anchor).unwrap()
        );
    }

    #[test]
    fn product_sample_is_never_stale() {
        for anchor in [
            "2026-11-02T12:00:00Z",
            "2028-02-29T23:59:59Z",
            "2027-01-01T00:00:00Z",
            "2026-06-01T00:00:00Z",
        ] {
            let mut debug_draws_stale = false;
            for seed in (0..48).chain([280]) {
                let snapshot = product_demo_dashboard_at(seed, anchor).unwrap();
                assert_ne!(
                    snapshot.overall_status,
                    ProviderStatus::Stale,
                    "seed {seed} at {anchor}"
                );
                assert!(
                    snapshot
                        .accounts
                        .iter()
                        .all(|account| account.status != ProviderStatus::Stale),
                    "seed {seed} at {anchor}"
                );
                // A shared source drawn stale in Debug would be stale here without the gate.
                debug_draws_stale |= debug_multi_provider_dashboard_at(seed, Some(anchor))
                    .unwrap()
                    .accounts
                    .iter()
                    .any(|account| {
                        account.status == ProviderStatus::Stale
                            && account.source.explicit_connection() != Some("anthropic.plan")
                    });
            }
            assert!(debug_draws_stale, "no Debug seed draws stale at {anchor}");
        }
    }

    #[test]
    fn product_sample_rebases_every_source_to_its_anchor() {
        for anchor in [
            "2028-02-29T23:59:59Z",
            "2027-01-01T00:00:00Z",
            "2026-06-01T00:00:00Z",
            "2026-11-02T12:00:00Z",
        ] {
            let time = DemoTime::parse(anchor).unwrap();
            let next_month = time.month_start(true).unwrap().stamp();
            let snapshot = product_demo_dashboard_at(7, anchor).unwrap();
            assert_eq!(snapshot.generated_at.as_str(), anchor);
            assert_eq!(connections(&snapshot), PRODUCT_CONNECTIONS);
            for account in &snapshot.accounts {
                assert_eq!(
                    account.last_successful_sync_at.as_ref().unwrap().as_str(),
                    anchor
                );
                for bucket in &account.buckets {
                    let start = DemoTime::parse(bucket.start_at.as_str()).unwrap();
                    let end = DemoTime::parse(bucket.end_at.as_str()).unwrap();
                    assert_eq!(start.0.rem_euclid(DAY_SECONDS), 0);
                    assert_eq!(end.0 - start.0, DAY_SECONDS);
                    assert!(start.0 <= time.day_start().0);
                }
                for meter in &account.allowances {
                    if meter.id.starts_with("cursor-") {
                        assert_eq!(meter.resets_at.as_ref().unwrap().as_str(), next_month);
                    }
                }
            }
            let cursor = &snapshot.accounts[4];
            assert_eq!(cursor.today.spent.is_some(), time.0 > time.day_start().0);
            assert_eq!(
                cursor.week.spent.is_some(),
                time.0 > time.week_start().unwrap().0
            );
            assert_eq!(
                cursor.month.spent.is_some(),
                time.0 > time.month_start(false).unwrap().0
            );
        }
        for anchor in ["", "2026-02-29T12:00:00Z", "2026-11-02T12:00:00+00:00"] {
            assert!(
                matches!(
                    product_demo_dashboard_at(7, anchor),
                    Err(DebugDemoDashboardError::InvalidAnchor)
                ),
                "{anchor:?}"
            );
        }
    }

    #[test]
    fn dated_input_refuses_invalid_anchors_and_retains_unknowns() {
        for anchor in [
            "",
            "not a date",
            "2026-02-29T12:00:00Z",
            "2026-04-31T00:00:00Z",
            "2026-11-02T24:00:00Z",
            "2026-11-02T12:00:60Z",
            "2026-11-02T12:00:00+00:00",
            "2026-11-02T12:00:00.1Z",
            "0000-01-01T00:00:00Z",
            "0000-06-01T00:00:00Z",
            "0001-01-01T00:00:00Z",
            "9999-12-31T12:00:00Z",
            "2026-11-02T12:00:00Z\0",
        ] {
            assert!(
                matches!(
                    debug_multi_provider_dashboard_at(280, Some(anchor)),
                    Err(DebugDemoDashboardError::InvalidAnchor)
                ),
                "{anchor:?}"
            );
        }
        let mut account =
            claude_plan_account(Some(DemoTime::parse("2026-11-02T12:00:00Z").unwrap())).unwrap();
        account.allowances[0].used_percent = None;
        account.allowances[0].status = ProviderStatus::Unknown;
        let mut purchased = account.allowances[0].clone();
        purchased.id = "purchased".to_string();
        purchased.source = AllowanceSource::Purchased;
        purchased.limit = Some(credits(500));
        purchased.remaining = Some(credits(400));
        account.allowances.push(purchased);
        let unknowns = account.allowances.clone();
        let scrambled = scramble_account(
            &mut SeedRng(280),
            account,
            ScrambleMode::Allowances,
            true,
            DemoVariant::Debug,
        );
        assert_eq!(scrambled.allowances[0], unknowns[0]);
        assert_eq!(scrambled.allowances.last(), unknowns.last());
    }

    #[test]
    fn demo_purchased_credits_are_glanceable_integers() {
        let snapshot = debug_multi_provider_dashboard(42).expect("demo dashboard");
        let mut saw_purchased = false;
        for account in &snapshot.accounts {
            for allowance in &account.allowances {
                if !matches!(allowance.source, AllowanceSource::Purchased) || allowance.unlimited {
                    continue;
                }
                saw_purchased = true;

                if let Some(limit) = &allowance.limit {
                    let value: i64 = limit.value.parse().expect("integer limit");
                    assert_eq!(limit.unit, QuantityUnit::Credits);
                    assert!(
                        DEMO_CREDIT_LIMITS.contains(&value),
                        "unexpected demo limit {value}"
                    );
                }

                for quantity in [allowance.remaining.as_ref(), allowance.used.as_ref()]
                    .into_iter()
                    .flatten()
                {
                    assert_eq!(quantity.unit, QuantityUnit::Credits);
                    let value: i64 = quantity.value.parse().expect("integer credits");
                    assert!(value >= 0, "credits must be non-negative, got {value}");
                }

                if allowance.limit.is_none() {
                    assert_eq!(allowance.used_percent, None);
                    assert_eq!(allowance.status, ProviderStatus::Ok);
                    if let Some(remaining) = &allowance.remaining {
                        let value: i64 = remaining.value.parse().expect("integer remaining");
                        assert!(
                            DEMO_CREDIT_BALANCES.contains(&value),
                            "unexpected demo balance {value}"
                        );
                    }
                }
            }
        }
        assert!(
            saw_purchased,
            "demo dashboard should include purchased meters"
        );
    }
}
