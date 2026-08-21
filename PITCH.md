# SubscriptionManager — pitch

**Recurring SaaS billing, on-chain.** Merchants sell subscriptions in ERC20
without holding keys to customer funds and without running a billing cron.
Subscribers approve once; anyone can run the keeper that charges due
subscriptions.

## The edge

An on-chain subscription is a standing permission to pull funds — the risk is
being over-charged. This contract removes that risk by construction, not by
trust:

- **Over-charge-proof.** Each charge advances the clock by exactly one period,
  so collection is mathematically capped at one `amount` per elapsed period, no
  matter who calls or how long the sub lay dormant. Never early, never more than
  owed.
- **Non-custodial.** The contract holds nothing; every charge is a direct
  subscriber → merchant + fee transfer. No balance to drain, no admin path to
  user funds.
- **Spending cap even under unlimited allowance.** A subscriber can bind a
  lifetime `maxTotal` the contract enforces regardless of the ERC20 approval —
  the guarantee `approve(max)` can't give.

## For each side

- **Merchants:** one call to create a plan, then get paid automatically every
  period. No custody, no invoicing, no chasing renewals.
- **Subscribers:** one `approve` is a card on file you fully control — cancel
  anytime, optional lifetime cap, optional free trial, and a lapsed balance just
  skips the charge instead of piling up debt.
- **Keepers:** `charge` (and `chargeBatch`) are permissionless — a natural home
  for keeper/automation networks.

## Revenue

A bounded protocol fee (≤ 5%) is skimmed on every charge and routed to
`feeRecipient`. Recurring volume compounds into recurring protocol income.

The over-charge bound isn't a claim — it's enforced by a stateful
fund-conservation invariant and the exact one-period-advance invariant in the
test suite (39 tests, 3 invariants). Unaudited; review before use.
