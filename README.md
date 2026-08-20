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

## Deep dive (v2): hardening + spending cap, free trial, chargeBatch

A second security + optimization pass audited the money paths line by line and
added three subscriber-protective features, all fully tested.

**Security review — no exploitable bug found.** The two highest-risk behaviors
were verified correct:

- **Dormant-sub catch-up.** A subscription left uncharged for many periods is
  billed *exactly* once per elapsed period (the immediate first charge plus one
  per period boundary), each pulling exactly `amount`, never more and never
  ahead of time. Each `charge` advances `nextChargeTime` by exactly one `period`
  and reverts once caught up. It can never be drained beyond what is owed.
- **Per-period over-charge bound.** No batch/loop can collect more than one
  `amount` per elapsed period; the due-check gates every call.

Fund conservation under fee-on-transfer tokens, clean revert-and-retry on
insufficient allowance/balance (no state change), permissionless-charge safety
(funds only move subscriber -> merchant/feeRecipient), reentrancy (`nonReentrant`
+ CEI), and cancel/plan gating were all re-confirmed sound.

**New features (opt-in, backward-compatible):**

- **Lifetime spending cap.** `subscribeWithOptions(planId, maxTotal, ...)` caps
  the total that can ever be pulled, independent of the ERC20 allowance — a hard
  ceiling even under an unlimited `approve`. Charges past the cap revert
  (`SpendingCapExceeded`); `remainingBudget(subId)` reports what's left.
- **Free trial / delayed first charge.** `subscribeWithOptions(planId, _, true)`
  defers the first charge by one `period` instead of billing on signup.
- **`chargeBatch(subIds[])`.** Permissionless keeper batch; each id is settled
  through the same guarded `charge` path, and any individual failure (not due,
  canceled, cap reached, underfunded) is skipped without reverting the batch.
  Returns the number charged.
- **Views:** `nextCharge(subId)`, `remainingBudget(subId)`; `isChargeable` and
  `dueAmount` now also reflect the cap.

Plain `subscribe(planId)` is unchanged (uncapped, first-charge-now). Tests cover
dormant catch-up, the over-charge bound, the cap (incl. retry-safety), the
trial, and batch behavior; the invariant suite gained a cap-never-breached
invariant and now fuzzes capped/trial subs. Mutating the period-advance or the
due-check makes tests fail. Hot-path `charge` gas is essentially flat for the
uncapped case (+~100 gas for the cap branch, offset by cached storage reads).

## License

MIT
