# SubscriptionManager — pitch

**Stripe-style recurring billing, on-chain.** Merchants sell subscriptions
without holding keys to customer funds, and without running their own billing
cron. Customers approve once; a decentralized keeper network does the rest.

- **For merchants:** create a plan in one call, get paid automatically every
  period. No custody, no invoicing, no chasing renewals.
- **For subscribers:** one `approve` = a card on file you fully control. Cancel
  anytime; you can never be charged more than the agreed amount per period, and
  a lapsed balance just skips the charge instead of piling up debt.
- **For keepers:** `charge` is permissionless, so anyone can run the billing
  bot — a natural home for keeper/automation networks.
- **Revenue built in:** a bounded protocol fee (<= 5%) is skimmed on every
  charge and routed to `feeRecipient`. Recurring volume compounds into recurring
  protocol income.

The safety core — advance by exactly one period per charge — means the
permissionless design can't be abused to drain a subscriber: the contract
mathematically caps collection at one `amount` per elapsed `period`, proven by a
stateful fund-conservation invariant.
