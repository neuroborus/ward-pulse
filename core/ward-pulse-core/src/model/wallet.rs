use std::fmt;

use serde::Deserialize;

use super::{CreditSource, CreditState, CurrencyCode, DateTimeUtc, Money};

/// A wallet reading could not be represented by the supported balance contract.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum WalletBalanceError {
    UnsupportedCurrency,
    InvalidAmount,
    MinorUnitOverflow,
}

impl fmt::Display for WalletBalanceError {
    fn fmt(&self, formatter: &mut fmt::Formatter<'_>) -> fmt::Result {
        formatter.write_str(match self {
            Self::UnsupportedCurrency => "unsupported wallet currency",
            Self::InvalidAmount => "invalid wallet balance amount",
            Self::MinorUnitOverflow => "wallet balance exceeds the minor-unit range",
        })
    }
}

impl std::error::Error for WalletBalanceError {}

impl CreditState {
    /// Normalizes a fixed-point wallet amount without rounding or using floats.
    pub fn from_wallet_balance(
        currency: CurrencyCode,
        amount: Option<&str>,
    ) -> Result<Self, WalletBalanceError> {
        validate_currency(&currency)?;
        let mut credit = Self {
            remaining: None,
            remaining_exact: None,
            wallet_currency: Some(currency.clone()),
            granted: None,
            expires_at: None,
            source: CreditSource::Provider,
        };
        if let Some(amount) = amount {
            let (whole, fraction) = decimal_parts(amount)?;
            if has_sub_minor_units(fraction) {
                credit.remaining_exact = Some(amount.to_owned());
            } else {
                let mut digits = whole.to_owned();
                for index in 0..2 {
                    digits.push(char::from(*fraction.as_bytes().get(index).unwrap_or(&b'0')));
                }
                let units = digits
                    .parse()
                    .map_err(|_| WalletBalanceError::MinorUnitOverflow)?;
                credit.remaining = Some(Money::minor_units(units, currency));
            }
        }
        Ok(credit)
    }
}

fn validate_currency(currency: &CurrencyCode) -> Result<(), WalletBalanceError> {
    match currency.as_str() {
        "USD" | "CNY" => Ok(()),
        _ => Err(WalletBalanceError::UnsupportedCurrency),
    }
}

fn decimal_parts(amount: &str) -> Result<(&str, &str), WalletBalanceError> {
    let is_digits = |part: &str| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit());
    let (whole, fraction) = amount.split_once('.').unwrap_or((amount, ""));
    if !is_digits(whole.strip_prefix('-').unwrap_or(whole))
        || (amount.contains('.') && !is_digits(fraction))
    {
        return Err(WalletBalanceError::InvalidAmount);
    }
    Ok((whole, fraction))
}

fn has_sub_minor_units(fraction: &str) -> bool {
    fraction.bytes().skip(2).any(|digit| digit != b'0')
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub(super) struct CreditStateWire {
    remaining: Option<Money>,
    remaining_exact: Option<String>,
    wallet_currency: Option<CurrencyCode>,
    granted: Option<Money>,
    expires_at: Option<DateTimeUtc>,
    source: CreditSource,
}

impl TryFrom<CreditStateWire> for CreditState {
    type Error = WalletBalanceError;

    fn try_from(wire: CreditStateWire) -> Result<Self, Self::Error> {
        if let Some(currency) = &wire.wallet_currency {
            validate_currency(currency)?;
            if wire
                .remaining
                .as_ref()
                .is_some_and(|amount| &amount.currency != currency)
            {
                return Err(WalletBalanceError::InvalidAmount);
            }
        }
        if let Some(amount) = &wire.remaining_exact {
            if wire.remaining.is_some()
                || wire.wallet_currency.is_none()
                || !has_sub_minor_units(decimal_parts(amount)?.1)
            {
                return Err(WalletBalanceError::InvalidAmount);
            }
        }
        Ok(Self {
            remaining: wire.remaining,
            remaining_exact: wire.remaining_exact,
            wallet_currency: wire.wallet_currency,
            granted: wire.granted,
            expires_at: wire.expires_at,
            source: wire.source,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn wallet_wire_rejects_conflicting_or_mismatched_amounts() {
        let base = json!({
            "walletCurrency": "CNY",
            "remaining": {"currency": "CNY", "minorUnits": 0},
            "granted": null,
            "expiresAt": null,
            "source": "provider",
        });
        for (field, invalid) in [
            ("remainingExact", json!("0.001")),
            ("remaining", json!({"currency": "USD", "minorUnits": 0})),
            ("walletCurrency", json!("EUR")),
        ] {
            let mut value = base.clone();
            value[field] = invalid;
            assert!(serde_json::from_value::<CreditState>(value).is_err());
        }
        let mut exact = base;
        exact["remaining"] = json!(null);
        exact["remainingExact"] = json!("0.01000");
        assert!(serde_json::from_value::<CreditState>(exact.clone()).is_err());
        exact["remainingExact"] = json!("0.01001");
        assert!(serde_json::from_value::<CreditState>(exact.clone()).is_ok());
        exact.as_object_mut().unwrap().remove("walletCurrency");
        assert!(serde_json::from_value::<CreditState>(exact).is_err());
    }

    #[test]
    fn wallet_minor_units_are_exact_and_checked() {
        let units = |amount| {
            CreditState::from_wallet_balance("USD".into(), Some(amount))
                .map(|credit| credit.remaining.unwrap().minor_units)
        };
        assert_eq!(units("12.3400"), Ok(1_234));
        assert_eq!(units("-92233720368547758.08"), Ok(i64::MIN));
        assert_eq!(
            units("92233720368547758.08"),
            Err(WalletBalanceError::MinorUnitOverflow)
        );
    }
}
