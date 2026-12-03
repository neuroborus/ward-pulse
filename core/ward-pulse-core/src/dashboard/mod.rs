use crate::budget::calculate_budget_state;
use crate::model::{
    BudgetPeriod, BudgetState, DashboardSnapshot, Money, ProviderSnapshot, ProviderStatus,
    WatchSummary,
};
use crate::time::DateTimeUtc;

pub fn build_dashboard_snapshot(
    generated_at: DateTimeUtc,
    accounts: Vec<ProviderSnapshot>,
) -> DashboardSnapshot {
    let today_total = total_state(
        BudgetPeriod::Today,
        accounts.iter().map(|account| &account.today),
    );
    let week_total = total_state(
        BudgetPeriod::Week,
        accounts.iter().map(|account| &account.week),
    );
    let month_total = total_state(
        BudgetPeriod::Month,
        accounts.iter().map(|account| &account.month),
    );
    // App-bar / overall pulse reflects connected providers — not local budget
    // cards. Budget totals without a configured limit stay Unknown and must not
    // bury Ok provider sync behind a misleading Unknown chrome.
    let overall_status = ProviderStatus::worst(accounts.iter().map(|account| account.status));

    // Alerts and observations stay empty until the shell applies user rules.
    let watch_summary = WatchSummary {
        today_used_percent: today_total.used_percent,
        week_used_percent: week_total.used_percent,
        status: overall_status,
    };

    DashboardSnapshot {
        generated_at,
        overall_status,
        accounts,
        today_total,
        week_total,
        month_total,
        alerts: Vec::new(),
        alert_conditions: Vec::new(),
        watch_summary,
    }
}

fn total_state<'a>(
    period: BudgetPeriod,
    states: impl Iterator<Item = &'a BudgetState>,
) -> BudgetState {
    let mut spent = MoneyTotal::default();
    let mut projected_total = MoneyTotal::default();

    for state in states {
        if let Some(value) = &state.spent {
            spent.add(value);
        }
        if let Some(value) = &state.projected_total {
            projected_total.add(value);
        }
    }

    // Limits are set per connection, so a sum of them is a ceiling nobody chose:
    // spend from every connection measured against the few that have a limit.
    // The aggregate reports money and leaves percentage to the connection cards.
    calculate_budget_state(
        period,
        spent.into_option(),
        None,
        projected_total.into_option(),
    )
}

#[derive(Default)]
enum MoneyTotal {
    #[default]
    Empty,
    Sum(Money),
    MixedCurrencies,
}

impl MoneyTotal {
    fn add(&mut self, next: &Money) {
        match self {
            Self::Empty => *self = Self::Sum(next.clone()),
            Self::Sum(total) if total.currency == next.currency => {
                total.minor_units += next.minor_units;
            }
            Self::Sum(_) | Self::MixedCurrencies => *self = Self::MixedCurrencies,
        }
    }

    fn into_option(self) -> Option<Money> {
        match self {
            Self::Sum(total) => Some(total),
            Self::Empty | Self::MixedCurrencies => None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn usd(cents: i64) -> Money {
        Money::minor_units(cents, "USD")
    }

    fn eur(cents: i64) -> Money {
        Money::minor_units(cents, "EUR")
    }

    fn budget_state(period: BudgetPeriod, spent: Money, limit: Money) -> BudgetState {
        calculate_budget_state(period, Some(spent), Some(limit), None)
    }

    fn provider_snapshot(account_id: &str, today: BudgetState) -> ProviderSnapshot {
        ProviderSnapshot {
            account_id: account_id.to_string(),
            source: crate::model::ProviderSource::from_legacy(
                crate::model::ProviderKind::Mock,
                None,
            ),
            history_owner: None,
            status: ProviderStatus::Ok,
            today,
            week: budget_state(BudgetPeriod::Week, usd(0), usd(100)),
            month: budget_state(BudgetPeriod::Month, usd(0), usd(100)),
            api_funds_available: None,
            credits: Vec::new(),
            allowances: Vec::new(),
            buckets: Vec::new(),
            model_breakdown: Vec::new(),
            last_successful_sync_at: None,
            last_error: None,
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
        }
    }

    #[test]
    fn sums_spend_but_never_limits() {
        let snapshot = build_dashboard_snapshot(
            DateTimeUtc::from("2026-06-27T18:42:00Z"),
            vec![
                provider_snapshot("a", budget_state(BudgetPeriod::Today, usd(100), usd(1_000))),
                provider_snapshot("b", budget_state(BudgetPeriod::Today, usd(200), usd(1_000))),
            ],
        );

        assert_eq!(snapshot.today_total.spent, Some(usd(300)));
        assert_eq!(snapshot.today_total.limit, None);
        assert_eq!(snapshot.today_total.remaining, None);
        assert_eq!(snapshot.today_total.used_percent, None);
    }

    #[test]
    fn omits_total_when_currencies_are_mixed() {
        let snapshot = build_dashboard_snapshot(
            DateTimeUtc::from("2026-06-27T18:42:00Z"),
            vec![
                provider_snapshot("a", budget_state(BudgetPeriod::Today, usd(100), usd(1_000))),
                provider_snapshot("b", budget_state(BudgetPeriod::Today, eur(200), eur(1_000))),
            ],
        );

        assert_eq!(snapshot.today_total.spent, None);
        assert_eq!(snapshot.today_total.status, ProviderStatus::Unknown);
    }

    #[test]
    fn overall_status_follows_providers_not_unconfigured_budgets() {
        let open_budget = calculate_budget_state(BudgetPeriod::Today, None, None, None);
        assert_eq!(open_budget.status, ProviderStatus::Unknown);

        let snapshot = build_dashboard_snapshot(
            DateTimeUtc::from("2026-06-27T18:42:00Z"),
            vec![ProviderSnapshot {
                account_id: "codex".to_string(),
                source: crate::model::ProviderSource::from_legacy(
                    crate::model::ProviderKind::Mock,
                    None,
                ),
                history_owner: None,
                status: ProviderStatus::Ok,
                today: open_budget.clone(),
                week: open_budget.clone(),
                month: open_budget,
                api_funds_available: None,
                credits: Vec::new(),
                allowances: Vec::new(),
                buckets: Vec::new(),
                model_breakdown: Vec::new(),
                last_successful_sync_at: None,
                last_error: None,
                budget_coverage_end_exclusive: None,
                usage_coverage: None,
            }],
        );

        assert_eq!(snapshot.today_total.status, ProviderStatus::Unknown);
        assert_eq!(snapshot.overall_status, ProviderStatus::Ok);
    }
}
