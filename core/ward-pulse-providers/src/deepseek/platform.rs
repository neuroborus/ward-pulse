use std::collections::HashSet;
use std::fmt;

use serde::Deserialize;
use ward_pulse_core::budget::calculate_budget_state;
use ward_pulse_core::model::{
    BudgetPeriod, CreditState, ProviderConnectionId, ProviderSnapshot, ProviderSource,
    ProviderStatus, WalletBalanceError,
};
use ward_pulse_core::time::DateTimeUtc;

use crate::report_time::{utc_from_unix_parts, MICROS_PER_SECOND};
use crate::{BucketCapabilities, BudgetSpendCoverage, ProviderCapabilities, PurchasedAllowance};

pub(crate) const CAPABILITIES: ProviderCapabilities = ProviderCapabilities {
    supports_cost: false,
    supports_tokens: false,
    supports_requests: false,
    supports_credits: true,
    supports_prepaid_wallet: true,
    phone_daily_count_allowance_id: None,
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
pub struct DeepSeekReportSnapshot {
    pub generated_at: DateTimeUtc,
    pub provider_snapshot: ProviderSnapshot,
}

#[derive(Debug)]
pub enum DeepSeekReportError {
    Json(serde_json::Error),
    InvalidRetrievalTime,
    DuplicateCurrency,
    Balance(WalletBalanceError),
}

impl fmt::Display for DeepSeekReportError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::Json(error) => write!(
                formatter,
                "invalid DeepSeek balance JSON at line {} column {}",
                error.line(),
                error.column()
            ),
            Self::InvalidRetrievalTime => formatter.write_str("invalid DeepSeek retrieval time"),
            Self::DuplicateCurrency => formatter.write_str("duplicate DeepSeek balance currency"),
            Self::Balance(error) => write!(formatter, "{error}"),
        }
    }
}

impl std::error::Error for DeepSeekReportError {
    fn source(&self) -> Option<&(dyn std::error::Error + 'static)> {
        match self {
            Self::Json(error) => Some(error),
            Self::Balance(error) => Some(error),
            _ => None,
        }
    }
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Report {
    account_id: String,
    retrieved_at_micros: i64,
    balance_json: String,
}

#[derive(Deserialize)]
struct BalanceResponse {
    is_available: bool,
    balance_infos: Vec<BalanceRow>,
}

#[derive(Deserialize)]
struct BalanceRow {
    currency: String,
    total_balance: Option<String>,
}

/// Normalizes an account-wide prepaid balance response without deriving spend.
pub fn deepseek_platform_snapshot_from_report_json(
    report_json: &str,
) -> Result<DeepSeekReportSnapshot, DeepSeekReportError> {
    use DeepSeekReportError::{Balance, DuplicateCurrency, InvalidRetrievalTime, Json};

    let report: Report = serde_json::from_str(report_json).map_err(Json)?;
    let response: BalanceResponse = serde_json::from_str(&report.balance_json).map_err(Json)?;
    let retrieved_at = utc_from_unix_parts(
        report.retrieved_at_micros.div_euclid(MICROS_PER_SECOND),
        report.retrieved_at_micros.rem_euclid(MICROS_PER_SECOND),
    )
    .filter(|stamp| {
        stamp.as_str().starts_with(|c: char| c.is_ascii_digit())
            && stamp.as_str().as_bytes().get(4) == Some(&b'-')
    })
    .ok_or(InvalidRetrievalTime)?;

    let mut currencies = HashSet::new();
    let mut credits = Vec::new();
    for row in &response.balance_infos {
        if !currencies.insert(row.currency.as_str()) {
            return Err(DuplicateCurrency);
        }
        credits.push(
            CreditState::from_wallet_balance(
                row.currency.as_str().into(),
                row.total_balance.as_deref(),
            )
            .map_err(Balance)?,
        );
    }

    Ok(DeepSeekReportSnapshot {
        generated_at: retrieved_at.clone(),
        provider_snapshot: ProviderSnapshot {
            account_id: report.account_id,
            source: ProviderSource::connection(ProviderConnectionId::DeepSeekPlatform),
            history_owner: None,
            status: ProviderStatus::Ok,
            today: calculate_budget_state(BudgetPeriod::Today, None, None, None),
            week: calculate_budget_state(BudgetPeriod::Week, None, None, None),
            month: calculate_budget_state(BudgetPeriod::Month, None, None, None),
            budget_coverage_end_exclusive: None,
            usage_coverage: None,
            api_funds_available: Some(response.is_available),
            credits,
            allowances: Vec::new(),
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
    use ward_pulse_core::model::Money;

    fn normalize(balance_json: &str) -> Result<ProviderSnapshot, DeepSeekReportError> {
        deepseek_platform_snapshot_from_report_json(
            &json!({
                "accountId": "deepseek-local",
                "retrievedAtMicros": 1_709_251_200_123_456_i64,
                "balanceJson": balance_json,
            })
            .to_string(),
        )
        .map(|report| report.provider_snapshot)
    }

    #[test]
    fn insufficient_funds_keeps_unknown_and_reported_balances() {
        let zero = normalize(include_str!(
            "../../../../fixtures/providers/deepseek/balance_zero.json"
        ))
        .unwrap();
        let fine = normalize(include_str!(
            "../../../../fixtures/providers/deepseek/balance_subcent.json"
        ))
        .unwrap();
        for account in [&zero, &fine] {
            assert_eq!(account.status, ProviderStatus::Ok);
            assert_eq!(account.api_funds_available, Some(false));
            assert_eq!(account.credits.len(), 2);
            let usd = &account.credits[0];
            assert_eq!(usd.wallet_currency.as_ref().unwrap().as_str(), "USD");
            assert_eq!(usd.remaining, None);
            assert_eq!(usd.remaining_exact, None);
            let cny = &account.credits[1];
            assert_eq!(cny.wallet_currency.as_ref().unwrap().as_str(), "CNY");
            assert_eq!(cny.granted, None);
            assert_eq!(account.today.spent, None);
            assert!(account.allowances.is_empty());
            assert!(account.buckets.is_empty());
        }
        assert_eq!(
            zero.credits[1].remaining,
            Some(Money::minor_units(0, "CNY"))
        );
        assert_eq!(zero.credits[1].remaining_exact, None);
        assert_eq!(fine.credits[1].remaining, None);
        assert_eq!(
            fine.credits[1].remaining_exact.as_deref(),
            Some("0.000123450")
        );
    }

    #[test]
    fn malformed_amounts_and_unsupported_or_repeated_currencies_are_rejected() {
        let response = |rows| json!({"is_available": true, "balance_infos": rows}).to_string();
        for amount in [json!("1e-3"), json!("0."), json!(" 0.001"), json!(0.01)] {
            let payload = response(json!([{"currency": "USD", "total_balance": amount}]));
            assert!(normalize(&payload).is_err());
        }
        let payload = response(json!([{"currency": "EUR"}]));
        assert!(matches!(
            normalize(&payload),
            Err(DeepSeekReportError::Balance(
                WalletBalanceError::UnsupportedCurrency
            ))
        ));
        let payload = response(json!([{"currency": "CNY"}, {"currency": "CNY"}]));
        assert!(matches!(
            normalize(&payload),
            Err(DeepSeekReportError::DuplicateCurrency)
        ));
    }
}
