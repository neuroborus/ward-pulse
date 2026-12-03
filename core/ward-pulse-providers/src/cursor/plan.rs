//! Cursor plan usage normalization.

#[cfg(test)]
use ward_pulse_core::model::ProviderKind;

use std::error::Error as StdError;
use std::fmt;

use serde::Deserialize;
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    AllowanceSource, AllowanceState, BudgetPeriod, ProviderConnectionId, ProviderSnapshot,
    ProviderSource, RecoveryRequirements,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::allowance::{credits_from_cents, percent_status, worst_status};
use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub const PROVIDER_NAME: &str = "Cursor";

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: false,
    supports_tokens: false,
    supports_requests: false,
    supports_credits: true,
    supports_prepaid_wallet: false,
    supports_plan_allowances: true,
    purchased_allowance: PurchasedAllowance::Balance,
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

#[derive(Clone, Debug, PartialEq)]
pub struct CursorPlanReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum CursorPlanReportError {
    Json(serde_json::Error),
}

impl fmt::Display for CursorPlanReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid Cursor usage summary JSON at line {} column {}",
                error.line(),
                error.column()
            ),
        }
    }
}

impl StdError for CursorPlanReportError {
    fn source(&self) -> Option<&(dyn StdError + 'static)> {
        match self {
            Self::Json(error) => Some(error),
        }
    }
}

/// Normalizes a sanitized Cursor dashboard usage-summary payload.
///
/// Pro+ / Ultra dashboards expose two included plan pools (`autoPercentUsed` =
/// Cursor Models, `apiPercentUsed` = Other Models). Either field identifies a
/// split report, even when its reading is null. Older payloads without either
/// field keep a single combined "Plan usage" bar.
pub fn cursor_plan_snapshot_from_report_json(
    report_json: &str,
) -> Result<CursorPlanReportSnapshot, CursorPlanReportError> {
    let report: RawReport =
        serde_json::from_str(report_json).map_err(CursorPlanReportError::Json)?;
    let mut allowances = Vec::new();
    let unlimited = report.is_unlimited.unwrap_or(false);
    let resets_at = report.billing_cycle_end.clone();

    if let Some(plan) = report
        .individual_usage
        .as_ref()
        .and_then(|usage| usage.plan.as_ref())
        .filter(|plan| plan.enabled.unwrap_or(true))
    {
        let split = plan.auto_percent_used.is_some() || plan.api_percent_used.is_some();
        let auto_percent = plan.auto_percent_used.flatten();
        let api_percent = plan.api_percent_used.flatten();
        let complete = if split {
            auto_percent.is_some() && api_percent.is_some()
        } else {
            let measured = percent_of(plan.used, plan.limit);
            let conflict = match (plan.total_percent_used, measured) {
                (Some(reported), Some(measured)) => (reported >= 100.0) != (measured >= 100.0),
                _ => false,
            };
            !conflict && (plan.total_percent_used.is_some() || measured.is_some() || unlimited)
        };
        if split {
            allowances.push(plan_pool_allowance(
                "cursor-plan-models",
                "Cursor Models",
                auto_percent,
                unlimited,
                resets_at.clone(),
            ));
            allowances.push(plan_pool_allowance(
                "cursor-plan-other",
                "Other Models",
                api_percent,
                unlimited,
                resets_at.clone(),
            ));
        } else {
            let used_percent = plan
                .total_percent_used
                .or_else(|| percent_of(plan.used, plan.limit));
            allowances.push(AllowanceState {
                recovery_requirements: None,
                id: "cursor-plan".to_string(),
                source: AllowanceSource::Plan,
                label: "Plan usage".to_string(),
                used_percent,
                used: plan.used.map(credits_from_cents),
                limit: plan.limit.map(credits_from_cents),
                remaining: plan.remaining.map(credits_from_cents),
                unlimited,
                window_minutes: None,
                resets_at: resets_at.clone(),
                status: percent_status(used_percent),
            });
        }
        for allowance in &mut allowances {
            allowance.recovery_requirements = Some(RecoveryRequirements {
                allowance_ids: vec![allowance.id.clone()],
                complete,
            });
        }
    }

    if let Some(on_demand) = report
        .individual_usage
        .as_ref()
        .and_then(|usage| usage.on_demand.as_ref())
        .filter(|value| value.enabled.unwrap_or(false))
    {
        let used_percent = percent_of(on_demand.used, on_demand.limit);
        allowances.push(AllowanceState {
            recovery_requirements: None,
            id: "cursor-on-demand".to_string(),
            source: AllowanceSource::Purchased,
            label: "On-demand usage".to_string(),
            used_percent,
            used: on_demand.used.map(credits_from_cents),
            limit: on_demand.limit.map(credits_from_cents),
            remaining: on_demand.remaining.map(credits_from_cents),
            // A missing limit is unknown, not unlimited.
            unlimited: false,
            window_minutes: None,
            resets_at,
            status: percent_status(used_percent),
        });
    }

    let status = worst_status(&allowances);
    let unknown_budget = |period| calculate_budget_state(period, None, None, None);

    Ok(CursorPlanReportSnapshot {
        generated_at: report.generated_at.clone(),
        provider_snapshot: ProviderSnapshot {
            account_id: report
                .account_id
                .unwrap_or_else(|| "cursor-local".to_string()),
            source: ProviderSource::connection(ProviderConnectionId::CursorPlan),
            history_owner: None,
            status,
            today: unknown_budget(BudgetPeriod::Today),
            week: unknown_budget(BudgetPeriod::Week),
            month: unknown_budget(BudgetPeriod::Month),
            api_funds_available: None,
            credits: Vec::new(),
            allowances,
            buckets: Vec::new(),
            model_breakdown: Vec::new(),
            last_successful_sync_at: Some(report.generated_at),
            last_error: None,
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
        },
    })
}

fn percent_of(used: Option<f64>, limit: Option<f64>) -> Option<f64> {
    match (used, limit) {
        (Some(used), Some(limit)) if limit > 0.0 => Some((used / limit) * 100.0),
        _ => None,
    }
}

fn plan_pool_allowance(
    id: &str,
    label: &str,
    used_percent: Option<f64>,
    unlimited: bool,
    resets_at: Option<DateTimeUtc>,
) -> AllowanceState {
    // Pool meters are percentage-first; shared plan used/limit cents are not
    // attributed per pool in usage-summary.
    AllowanceState {
        recovery_requirements: None,
        id: id.to_string(),
        source: AllowanceSource::Plan,
        label: label.to_string(),
        used_percent,
        used: None,
        limit: None,
        remaining: None,
        unlimited,
        window_minutes: None,
        resets_at,
        status: percent_status(used_percent),
    }
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawReport {
    #[serde(default)]
    account_id: Option<String>,
    generated_at: DateTimeUtc,
    #[serde(default)]
    billing_cycle_end: Option<DateTimeUtc>,
    #[serde(default)]
    is_unlimited: Option<bool>,
    #[serde(default)]
    individual_usage: Option<RawIndividualUsage>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawIndividualUsage {
    #[serde(default)]
    plan: Option<RawMeter>,
    #[serde(default)]
    on_demand: Option<RawMeter>,
}

#[derive(Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RawMeter {
    #[serde(default)]
    enabled: Option<bool>,
    #[serde(default)]
    used: Option<f64>,
    #[serde(default)]
    limit: Option<f64>,
    #[serde(default)]
    remaining: Option<f64>,
    #[serde(default, deserialize_with = "present_percent")]
    auto_percent_used: Option<Option<f64>>,
    #[serde(default, deserialize_with = "present_percent")]
    api_percent_used: Option<Option<f64>>,
    #[serde(default)]
    total_percent_used: Option<f64>,
}

// Serde's default handles an omitted field. A present null still names a pool.
fn present_percent<'de, D: serde::Deserializer<'de>>(
    deserializer: D,
) -> Result<Option<Option<f64>>, D::Error> {
    Option::deserialize(deserializer).map(Some)
}

#[cfg(test)]
mod tests {
    use ward_pulse_core::model::ProviderStatus;

    use super::*;

    const REPORT_FIXTURE: &str =
        include_str!("../../../../fixtures/providers/cursor/usage_summary.json");

    #[test]
    fn keeps_split_window_identity_when_both_readings_are_null() {
        let mut report: serde_json::Value = serde_json::from_str(REPORT_FIXTURE).unwrap();
        let normalize = |report: &serde_json::Value| {
            cursor_plan_snapshot_from_report_json(&report.to_string())
                .unwrap()
                .provider_snapshot
                .allowances
                .into_iter()
                .filter(|allowance| allowance.source == AllowanceSource::Plan)
                .collect::<Vec<_>>()
        };
        let recovered = normalize(&report);
        report["individualUsage"]["plan"]["autoPercentUsed"] = serde_json::Value::Null;
        report["individualUsage"]["plan"]["apiPercentUsed"] = serde_json::Value::Null;
        let unavailable = normalize(&report);
        assert_eq!(unavailable.len(), 2);
        for (window, recovered) in unavailable.iter().zip(&recovered) {
            assert_eq!(window.id, recovered.id);
            assert_eq!(window.label, recovered.label);
            assert_eq!(window.used_percent, None);
            assert_eq!(window.status, ProviderStatus::Unknown);
            assert!(!window.recovery_requirements.as_ref().unwrap().complete);
        }
        let plan = report["individualUsage"]["plan"].as_object_mut().unwrap();
        plan.remove("autoPercentUsed");
        plan.remove("apiPercentUsed");
        let combined = normalize(&report);
        assert_eq!(combined.len(), 1);
        assert_eq!(combined[0].id, "cursor-plan");
        assert!(combined[0].used_percent.is_some());
    }

    #[test]
    fn split_requirements_are_independent_and_partial_or_conflicting_shapes_are_unknown() {
        let mut report: serde_json::Value = serde_json::from_str(REPORT_FIXTURE).unwrap();
        let normalized = cursor_plan_snapshot_from_report_json(&report.to_string()).unwrap();
        for allowance in normalized
            .provider_snapshot
            .allowances
            .iter()
            .filter(|a| a.source == AllowanceSource::Plan)
        {
            let requirements = allowance.recovery_requirements.as_ref().unwrap();
            assert!(requirements.complete);
            assert_eq!(
                requirements.allowance_ids,
                std::slice::from_ref(&allowance.id)
            );
        }
        let plan = report["individualUsage"]["plan"].as_object_mut().unwrap();
        plan.remove("apiPercentUsed");
        let partial = cursor_plan_snapshot_from_report_json(&report.to_string()).unwrap();
        let partial_windows = &partial.provider_snapshot.allowances[..2];
        assert!(partial_windows.iter().all(|allowance| !allowance
            .recovery_requirements
            .as_ref()
            .unwrap()
            .complete));
        let unavailable = &partial_windows[1];
        let recovered = &normalized.provider_snapshot.allowances[1];
        assert_eq!(unavailable.id, recovered.id);
        assert_eq!(unavailable.label, recovered.label);
        assert_eq!(unavailable.used_percent, None);
        assert_eq!(unavailable.status, ProviderStatus::Unknown);
        assert_eq!(recovered.used_percent, Some(100.0));
        report["individualUsage"]["plan"]
            .as_object_mut()
            .unwrap()
            .remove("autoPercentUsed");
        report["individualUsage"]["plan"]["totalPercentUsed"] = serde_json::json!(100);
        let conflict = cursor_plan_snapshot_from_report_json(&report.to_string()).unwrap();
        assert!(
            !conflict.provider_snapshot.allowances[0]
                .recovery_requirements
                .as_ref()
                .unwrap()
                .complete
        );
    }

    #[test]
    fn normalizes_plan_pools_and_on_demand_meters() {
        let snapshot = cursor_plan_snapshot_from_report_json(REPORT_FIXTURE).expect("normalize");
        assert_eq!(
            snapshot
                .provider_snapshot
                .source
                .provider()
                .legacy_provider(),
            ProviderKind::Cursor
        );
        let allowances = &snapshot.provider_snapshot.allowances;
        assert_eq!(allowances.len(), 3);
        assert_eq!(allowances[0].id, "cursor-plan-models");
        assert_eq!(allowances[0].label, "Cursor Models");
        assert_eq!(allowances[0].used_percent, Some(47.0));
        assert_eq!(allowances[1].id, "cursor-plan-other");
        assert_eq!(allowances[1].label, "Other Models");
        assert_eq!(allowances[1].used_percent, Some(100.0));
        assert_eq!(allowances[2].id, "cursor-on-demand");
    }

    #[test]
    fn falls_back_to_combined_plan_without_pool_percents() {
        let report = REPORT_FIXTURE
            .replace("\"autoPercentUsed\": 47.0,\n      ", "")
            .replace("\"apiPercentUsed\": 100.0,\n      ", "");
        let snapshot = cursor_plan_snapshot_from_report_json(&report).expect("normalize");
        let plan = snapshot
            .provider_snapshot
            .allowances
            .iter()
            .find(|allowance| allowance.id == "cursor-plan")
            .expect("combined plan");
        assert_eq!(plan.label, "Plan usage");
        assert_eq!(plan.used_percent, Some(60.35));
    }

    #[test]
    fn keeps_an_omitted_on_demand_limit_unknown() {
        let report = REPORT_FIXTURE.replace("\"limit\": 100000,", "");
        let snapshot = cursor_plan_snapshot_from_report_json(&report).expect("normalize");
        let on_demand = snapshot
            .provider_snapshot
            .allowances
            .iter()
            .find(|allowance| allowance.id == "cursor-on-demand")
            .expect("on-demand allowance");

        assert_eq!(on_demand.limit, None);
        assert_eq!(on_demand.used_percent, None);
        assert!(!on_demand.unlimited);
        assert_eq!(on_demand.status, ProviderStatus::Unknown);
    }
}
