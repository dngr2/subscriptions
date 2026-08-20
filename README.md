# SubscriptionManager

On-chain recurring payments in a single Solidity contract. Merchants create
plans; subscribers approve the contract once (card-on-file) and are charged a
fixed amount every fixed period. Charging is **permissionless** — any keeper or
bot can trigger a due charge — and the protocol skims a bounded fee per charge.

## Model

- **Plans.** A merchant calls `createPlan(merchant, token, amount, period)` and
  gets a `planId`. `amount` is pulled every `period` seconds in the given ERC20.
  The merchant can `deactivatePlan(planId)` to stop *new* subscriptions;
  existing subscriptions keep running until the subscriber (or merchant) cancels.

- **Pull-based, card-on-file.** `subscribe(planId)` records a subscription but
  **moves no funds and takes no custody**. The subscriber instead grants this
  contract an ERC20 allowance (`approve`), exactly like leaving a card on file.
  Every charge is a direct `transferFrom(subscriber -> merchant/feeRecipient)`.
  Funds never sit in the contract.

- **First charge is immediate.** `subscribe` sets `nextChargeTime = block.timestamp`,
  so a subscription is chargeable right away. Set an allowance before or at
  subscribe time.

- **Permissionless keeper charge.** `charge(subId)` may be called by anyone once
  `block.timestamp >= nextChargeTime`. The caller (keeper/bot/merchant) receives
  nothing and cannot redirect funds — money only ever flows
  subscriber -> merchant + feeRecipient.

- **Per-period over-charge protection.** Each `charge` advances `nextChargeTime`
  by **exactly one `period`** — never "catch up to now". So at most one `amount`
  is collected per elapsed period: if three periods have passed, three separate
  `charge` calls succeed (one each) and a fourth reverts as not-yet-due. A
  subscriber can never be debited more than `amount` per `period`, no matter how
  many periods elapse or who calls.

- **Fails cleanly.** If allowance or balance is insufficient the whole call
  reverts and no state changes, so the charge can be retried after a top-up.

- **Protocol fee (revenue layer).** Each charge splits a bounded fee
  (`feeBps <= 500`, i.e. <= 5%) to `feeRecipient`, remainder to the merchant.
  The owner can update `feeBps` (bounded) and `feeRecipient`. No admin path can
  move user funds outside a due charge.

## API

| Function | Who | Effect |
|---|---|---|
| `createPlan(merchant, token, amount, period)` | anyone | new plan |
| `deactivatePlan(planId)` | plan merchant | blocks new subs |
| `subscribe(planId)` | subscriber | new subscription, `nextChargeTime = now` |
| `charge(subId)` | anyone (permissionless) | pull `amount` if due, split fee, advance one period |
| `cancel(subId)` | subscriber or merchant | stops all further charges |
| `setFeeBps / setFeeRecipient` | owner | bounded fee config |
| `isChargeable / dueAmount / previewCharge / getPlan / getSubscription` | view | reads |

## Test

Built and tested with [Foundry](https://book.getfoundry.sh/) (solc 0.8.26, via-ir, cancun).

```bash
forge test
```

Coverage includes the fee split, exact one-period advance, over-charge
protection (3 due -> 3 succeed, 4th reverts), clean revert + retry on
insufficient allowance/balance, cancel by subscriber and merchant, a
fee-on-transfer token, permissionless charging by a random third party, and a
stateful invariant (conservation of funds, monotonic per-period advance, never
charged before due) over a fuzzing handler.

## License

MIT
