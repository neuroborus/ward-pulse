use crate::model::{BudgetPeriod, BudgetState, Money, ProviderStatus};

pub const DEFAULT_BUDGET_WARN_AT_PERCENT: u8 = 80;

pub fn calculate_budget_state(
    period: BudgetPeriod,
    spent: Option<Money>,
    limit: Option<Money>,
    projected_total: Option<Money>,
) -> BudgetState {
    calculate_budget_state_with_warn_at(
        period,
        spent,
        limit,
        projected_total,
        DEFAULT_BUDGET_WARN_AT_PERCENT,
    )
}

pub fn calculate_budget_state_with_warn_at(
    period: BudgetPeriod,
    spent: Option<Money>,
    limit: Option<Money>,
    projected_total: Option<Money>,
    warn_at_percent: u8,
) -> BudgetState {
    // Percent and remaining only mean something inside one currency. Mixed input
    // stays Unknown instead of being silently subtracted across currencies.
    let comparable = match (&spent, &limit) {
        (Some(spent), Some(limit)) if spent.currency == limit.currency => Some((spent, limit)),
        _ => None,
    };

    let used_percent = comparable
        .filter(|(_, limit)| limit.minor_units > 0)
        .map(|(spent, limit)| (spent.minor_units as f64 / limit.minor_units as f64) * 100.0);

    let remaining = comparable.map(|(spent, limit)| {
        Money::minor_units(
            limit.minor_units.saturating_sub(spent.minor_units).max(0),
            limit.currency.clone(),
        )
    });

    let reached = |at| budget_threshold_reached(spent.as_ref(), limit.as_ref(), at);
    let warn_at_percent = warn_at_percent.clamp(1, 100);
    let status = match reached(100) {
        Some(true) => ProviderStatus::Error,
        Some(false) if reached(warn_at_percent) == Some(true) => ProviderStatus::Warning,
        Some(false) => ProviderStatus::Ok,
        None => ProviderStatus::Unknown,
    };

    BudgetState {
        period,
        spent,
        limit,
        remaining,
        used_percent,
        projected_total,
        status,
    }
}

/// Compares an integer used-percent threshold without rounding minor units.
/// Returns `None` when the amounts cannot define a usage ratio.
pub(crate) fn budget_threshold_reached(
    spent: Option<&Money>,
    limit: Option<&Money>,
    threshold: u8,
) -> Option<bool> {
    let (spent, limit) = (spent?, limit?);
    if spent.currency != limit.currency || limit.minor_units <= 0 {
        return None;
    }
    let scaled_spend = i128::from(spent.minor_units) * 100;
    let scaled_limit = i128::from(limit.minor_units) * i128::from(threshold);
    Some(scaled_spend >= scaled_limit)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn usd(cents: i64) -> Money {
        Money::minor_units(cents, "USD")
    }

    #[test]
    fn calculates_budget_percentage_and_remaining() {
        let state = calculate_budget_state(
            BudgetPeriod::Today,
            Some(usd(1_250)),
            Some(usd(5_000)),
            None,
        );

        assert_eq!(state.used_percent, Some(25.0));
        assert_eq!(state.remaining, Some(usd(3_750)));
        assert_eq!(state.status, ProviderStatus::Ok);
    }

    #[test]
    fn saturates_remaining_when_a_credit_exceeds_the_money_range() {
        let state = calculate_budget_state(
            BudgetPeriod::Today,
            Some(usd(i64::MIN)),
            Some(usd(i64::MAX)),
            None,
        );

        assert_eq!(state.remaining, Some(usd(i64::MAX)));
    }

    #[test]
    fn marks_budget_warning_at_eighty_percent() {
        let state = calculate_budget_state(
            BudgetPeriod::Week,
            Some(usd(8_000)),
            Some(usd(10_000)),
            None,
        );

        assert_eq!(state.status, ProviderStatus::Warning);
    }

    #[test]
    fn supports_custom_warning_thresholds() {
        let state = calculate_budget_state_with_warn_at(
            BudgetPeriod::Month,
            Some(usd(7_500)),
            Some(usd(10_000)),
            None,
            70,
        );

        assert_eq!(state.used_percent, Some(75.0));
        assert_eq!(state.status, ProviderStatus::Warning);
    }

    #[test]
    fn mixed_currencies_stay_unknown_instead_of_subtracting() {
        let state = calculate_budget_state(
            BudgetPeriod::Today,
            Some(usd(1_000)),
            Some(Money::minor_units(5_000, "EUR")),
            None,
        );

        assert_eq!(state.used_percent, None);
        assert_eq!(state.remaining, None);
        assert_eq!(state.status, ProviderStatus::Unknown);
    }

    #[test]
    fn clamps_zero_warning_threshold_to_one_percent() {
        let state = calculate_budget_state_with_warn_at(
            BudgetPeriod::Today,
            Some(usd(0)),
            Some(usd(10_000)),
            None,
            0,
        );

        assert_eq!(state.used_percent, Some(0.0));
        assert_eq!(state.status, ProviderStatus::Ok);
    }
}
